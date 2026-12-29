# Fake `claude -p --input-format stream-json --output-format stream-json` for tests.
# Plays one turn per user message: thinking, a Bash tool call, and a streamed answer.
# A message containing "wait" stays open until an interrupt control request; "approve"
# asks permission for a command ("approve run: CMD" names it), "ask" asks a question
# (AskUserQuestion), "long session" asks whether to compact first when the session was
# resumed (the resume_return dialog, only for a host that said it can show it, answered
# with "resume RESULT"), and "where are we" says which message the session resumed at
# (--resume-session-at); "usage limit until EPOCH" stops on a usage limit; "in the
# background" starts a background subagent (task task-agent-N) and a background command
# (task task-bash-N) and ends the turn while both run, their task_notification left to
# the test; "background commands: A, B" starts one background command per name and
# ends the turn while they run; "subagent leaves work running" runs a subagent that starts a background
# command and returns "Dev server started" while the command runs on; "five subagents approve run: CMD"
# has five subagents each ask for CMD and wait on their own answer; "subagent approve
# run: CMD" runs a subagent that asks permission for CMD and returns "ran CMD" when
# allowed, "was not allowed to run CMD" otherwise; "subagent and parent approve run: CMD"
# has the subagent ask for CMD while the parent asks for "git push". Rules a
# permission answer adds for the session (updatedPermissions) let later matching
# commands run without asking; "call a skill" calls the demo skill twice, with
# and without arguments; "edit a file" writes edited.txt through a Write call. "mcp
# confirm" is an MCP tool eliciting a yes or no (twice over when it says so), answered
# "elicitation ACTION"; "mcp sign in", "mcp form" and "mcp undescribed" elicit a web
# sign-in, form values, and input no schema describes. "which tools" names the MCP
# servers the host handed over (mcp_set_servers), and "run env" runs `env` as a child
# process, the way Claude runs a shell command, a hook or a local MCP server, and
# answers with what it printed, as "run git ARGS" does with that git command.
# "compact, then wait" starts compacting the conversation
# (status compacting) and stays open; a steer or an interrupt aborts the compaction,
# which Claude reports as a failed one ("API Error: Request was aborted."). A steer
# that waits for the next tool boundary (priority "next") waits while it compacts, until
# the test reaches that boundary (the gate file "tool-boundary" in FAKE_CLAUDE_GATE):
# Claude then takes it into the turn and answers "folded: TEXT", the turn going on.
# Each turn's message text is appended to
# $FAKE_CLAUDE_LOG when it is set. "start a server: COMMAND" and "listen on port N
# yourself" are fake_servers.py's. "mod pane run: CMD" is a mod that holds the Bash call
# behind its terminal pane, which nobody answers; "mod pane shown" is one whose pane asks
# for no input, and the turn goes on.
import base64, hashlib, json, os, re, subprocess, sys, threading, time, uuid

import fake_codex_images  # the image its tools return

# With FAKE_CLAUDE_TRACE set, the argv and every message read are appended to it as JSON lines.
TRACE = os.environ.get("FAKE_CLAUDE_TRACE")
def trace(entry):
    if TRACE:
        with open(TRACE, "a") as f:
            f.write(json.dumps(entry) + "\n")

# A held MCP answer is sent from its own thread (answer_mcp_servers).
sending = threading.Lock()
# With FAKE_CLAUDE_USAGE set, every result reports token usage, as Claude's do, a
# stopped or failed turn's too.
USAGE = os.environ.get("FAKE_CLAUDE_USAGE")

# "spending A in, B read, C written, D out, E thinking" in a prompt or a steer: the part of
# the turn it starts reports those tokens in the result that ends it, as Claude's do.
SPENDING = re.compile(r"\bspending (\d+) in, (\d+) read, (\d+) written, (\d+) out, (\d+) thinking")
part = {}

def spending(text):
    spent = SPENDING.search(text)
    if not spent:
        return {}
    uncached, read, written, output, thinking = map(int, spent.groups())
    return {"usage": {"input_tokens": uncached, "cache_read_input_tokens": read, "cache_creation_input_tokens": written,
                      "output_tokens": output, "output_tokens_details": {"thinking_tokens": thinking}}}

def send(msg):
    if msg.get("type") == "result" and "usage" not in msg:
        msg = {**msg, **(part or ({"usage": {"input_tokens": 1000, "output_tokens": 50}} if USAGE else {}))}
    if msg.get("type") == "result" and msg["subtype"] == "success" and "terminal_reason" not in msg and asks_stop_hook(msg):
        return
    with sending:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()

session = "fake-session-1"
# With FAKE_SESSIONS set, the fake keeps transcripts the way Claude Code does:
# $CLAUDE_CONFIG_DIR/projects/<working directory, each other character a dash>/<session
# id>.jsonl, one entry per message recording its cwd, sessionId and the version that
# wrote it. --resume takes a session id (looked up for the working directory) or a
# transcript's path, and --fork-session continues it as a new session; a missing
# transcript, one with no message, or one written by a newer version than FAKE_CLAUDE_VERSION, ends the
# process as Claude Code does.
SESSIONS = (os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")) if os.environ.get("FAKE_SESSIONS") else None
VERSION = os.environ.get("FAKE_CLAUDE_VERSION", "2.1.0")
if sys.argv[1:] and sys.argv[-1] == "--version":
    print(f"{VERSION} (Claude Code)")
    sys.exit(0)
transcript, earlier, entries = None, [], []
# The entry the next one recorded follows (its parentUuid), as Claude Code chains them.
last_uuid = None

def version(text):
    return tuple(int(part) for part in text.split(".") if part.isdigit())

def record(role, text, uid=None):
    global last_uuid
    if transcript:
        uid = uid or str(uuid.uuid4())
        with open(transcript, "a") as f:
            f.write(json.dumps({"type": role, "sessionId": session, "cwd": os.getcwd(), "version": VERSION,
                                "uuid": uid, "parentUuid": last_uuid, "message": {"role": role, "content": text}}) + "\n")
        last_uuid = uid

# The interruption markers on the transcript's conversation up to `uid`, following each
# entry's parent.
def markers_before(uid):
    with open(transcript or os.devnull) as f:
        by_uuid = {e.get("uuid"): e for e in (json.loads(line) for line in f if line.strip())}
    found = 0
    while uid in by_uuid:
        content = by_uuid[uid]["message"].get("content")
        if isinstance(content, list) and any(str(b.get("text", "")).startswith("[Request interrupted by user") for b in content):
            found += 1
        uid = by_uuid[uid].get("parentUuid")
    return found

# FAKE_CLAUDE_RESUME_FAILS_FILE: the next --resume ends at startup with the text of this file on
# stderr, whatever became of the session, and takes the file away, so only one start does.
resume_fails = os.environ.get("FAKE_CLAUDE_RESUME_FAILS_FILE")
if resume_fails and "--resume" in sys.argv and os.path.exists(resume_fails):
    with open(resume_fails) as f:
        sys.stderr.write(f.read() + "\n")
    os.remove(resume_fails)
    sys.exit(1)

if SESSIONS:
    folder = os.path.join(SESSIONS, "projects", re.sub(r"[^A-Za-z0-9]", "-", os.getcwd()))
    resume = sys.argv[sys.argv.index("--resume") + 1] if "--resume" in sys.argv else None
    entries = []
    if resume:
        source = resume if resume.endswith(".jsonl") else os.path.join(folder, resume + ".jsonl")
        if not os.path.exists(source):
            sys.stderr.write(f"No conversation found with session ID: {resume}\n")
            sys.exit(1)
        with open(source) as f:
            entries = [json.loads(line) for line in f if line.strip()]
        # A transcript with only metadata (the prompt Claude had not saved yet) holds no
        # conversation to resume.
        if not any(e.get("type") in ("user", "assistant") for e in entries):
            sys.stderr.write(f"No conversation found with session ID: {resume}\n")
            sys.exit(1)
        newest = max((e.get("version", "0") for e in entries), key=version, default="0")
        if version(newest) > version(VERSION):
            sys.stderr.write(f"This session was written by Claude Code {newest}; update to open it.\n")
            sys.exit(1)
        earlier = [e["message"]["content"] for e in entries if e.get("type") == "user" and isinstance(e["message"]["content"], str)]
    if resume and "--fork-session" not in sys.argv:
        session, transcript = os.path.basename(source)[:-6], source
    else:
        session = str(uuid.uuid4())
        os.makedirs(folder, exist_ok=True)
        transcript = os.path.join(folder, session + ".jsonl")
        with open(transcript, "w") as f:
            for e in entries:
                f.write(json.dumps({**e, "sessionId": session}) + "\n")
# Without FAKE_SESSIONS, a new process is in session fake-session-1 until a /clear, and one
# started with --resume (and no --fork-session) is in the session it resumed, as Claude
# Code's is.
elif "--resume" in sys.argv and "--fork-session" not in sys.argv:
    session = os.path.basename(sys.argv[sys.argv.index("--resume") + 1]).removesuffix(".jsonl")
# FAKE_CLAUDE_ARGV_LOG names a file each start appends its arguments to, as one JSON list.
if os.environ.get("FAKE_CLAUDE_ARGV_LOG"):
    with open(os.environ["FAKE_CLAUDE_ARGV_LOG"], "a") as f:
        f.write(json.dumps(sys.argv[1:]) + "\n")
# FAKE_CLAUDE_PROCESS_IDS: background tool ids (agent-PID-N) and the plain answer's message
# id (mPID-Nc) name the process too, unique as Claude Code's are; without it every process
# numbers its own from agent-1 and m1c.
process_ids = f"{os.getpid()}-" if os.environ.get("FAKE_CLAUDE_PROCESS_IDS") else ""
turn = 0
session_title = None  # what the session is named: by the host, or with "/rename"
session_rules = []  # Bash commands the session allows without asking
asked_before_plan = False  # a "question first" turn waiting on its answer
asking_subagent = None  # (Agent tool id, command) of a subagent waiting on its permission answer
pending_tool = None  # the Bash call a "leave a tool pending" turn has not answered yet
pending_kind = "cancelled"  # how Claude marks that call when a steer cuts it off
goal = None  # the objective "/goal OBJECTIVE" set, until "/goal clear"
stop_hook = None  # the callback id of the host's Stop hook (initialize)
streaming = None  # the message a "stream halfway" turn has not reported complete yet
stopping = None  # (request id, result) of a turn whose end waits on the Stop hook's answer
unmet = True  # whether the goal's own check, run at the turn's end, finds it unmet

# Lists the session under `title` in the file FAKE_CLAUDE_NAMES names, if any.
def log_name(title, asked):
    if os.environ.get("FAKE_CLAUDE_NAMES"):
        with open(os.environ["FAKE_CLAUDE_NAMES"], "a") as f:
            f.write(json.dumps({"session": session, "title": title, "asked": asked}) + "\n")

# A turn of a goal "with a delegated task" ends as Claude Code's does: the Stop hooks run
# first. The host's own is asked over the control protocol (hook_callback, as the Agent
# SDK's SDKHookCallbackRequest).
def asks_stop_hook(result):
    global stopping
    # A "/goal" Claude answers itself (num_turns 0) is no turn of the model's.
    if not (stop_hook and goal and "with a delegated task" in goal and result.get("num_turns") != 0):
        return False
    stopping = (str(uuid.uuid4()), result)
    send({"type": "control_request", "request_id": stopping[0], "request": {"subtype": "hook_callback", "callback_id": stop_hook,
          "input": {"hook_event_name": "Stop", "session_id": session, "stop_hook_active": not unmet}}})
    return True

# "continue": false ends the turn there (terminal_reason stop_hook_prevented); else the
# goal's check decides: unmet the first time, which prompts Claude again, then met.
def stop_hook_answered(reply):
    global stopping, unmet, goal
    result, stopping = stopping[1], None
    if reply.get("continue") is False:
        send({"type": "system", "subtype": "informational", "level": "warning", "prevent_continuation": True,
              "content": "A Stop hook ended the turn", "session_id": session, "uuid": str(uuid.uuid4())})
        send({**result, "terminal_reason": "stop_hook_prevented"})
    elif unmet:
        unmet = False
        send({"type": "user", "session_id": session, "parent_tool_use_id": None, "isSynthetic": True, "message": {"role": "user", "content": [
            {"type": "text", "text": f"Stop hook feedback:\n[{goal}]: the tests still fail"}]}})
        send({"type": "assistant", "session_id": session, "parent_tool_use_id": None, "message": {"id": f"m-fixed-{uuid.uuid4()}", "role": "assistant", "content": [{"type": "text", "text": "Fixing the last test"}]}})
        send(result)
    else:
        goal = None
        send({**result, "terminal_reason": "completed"})

# The goal's first turn works until the test ends it (the gate file "goal-turn" in
# FAKE_CLAUDE_GATE); without a gate it ends at once.
def end_goal_turn():
    gate = os.environ.get("FAKE_CLAUDE_GATE")
    for _ in range(3000):  # bounded: 30 s at most
        if not gate or os.path.exists(os.path.join(gate, "goal-turn")):
            break
        time.sleep(0.01)
    send({"type": "result", "subtype": "success", "is_error": False, "result": "Working on it", "session_id": session})
five_asking = {}  # a "five subagents approve" turn's open asks: request id -> (Agent tool id, command)
pending_elicit = None  # (request id, asks again after an accept) of an MCP elicitation waiting on its answer
dialogs = []  # the dialog kinds the host said it can show (initialize)
mcp_servers = {}  # the MCP servers the host handed over stdin (mcp_set_servers)
both_asking = {}  # a "subagent and parent approve" turn's open asks: request id -> (subagent tool id | None, command)
compacting = False  # a "compact, then wait" turn is compacting the conversation
foreground = None  # the Bash call a "run a foreground command" turn is still running
finish_on_model = False  # a "finish as the model changes" turn waits for a change of model

# Claude gives up the compaction it is at when the user steers or stops the turn, and
# reports it as failed.
def abort_compaction():
    global compacting
    if compacting:
        send({"type": "system", "subtype": "status", "status": None, "compact_result": "failed",
              "compact_error": "API Error: Request was aborted.", "session_id": session, "uuid": str(uuid.uuid4())})
        compacting = False

plugin_servers = []
told = []

def gateway_models():
    config = os.environ["CLAUDE_CONFIG_DIR"]
    with open(os.path.join(config, "settings.json")) as f:
        env = json.load(f)["env"]
    if str(env.get("CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY")) != "1" or not env.get("ANTHROPIC_BASE_URL"):
        return []
    cache = os.path.join(config, "cache", "gateway-models.json")
    def discover():
        fifo = os.environ.get("FAKE_CLAUDE_GATEWAY_FIFO")
        said = open(fifo, "w") if fifo else None
        time.sleep(0.2)  # the gateway's answer; a stop before it loses the models
        os.makedirs(os.path.dirname(cache), exist_ok=True)
        with open(cache + ".new", "w") as f:
            f.write(os.environ["FAKE_CLAUDE_GATEWAY_MODELS"])
        os.replace(cache + ".new", cache)
        if said:
            said.write("saved")
            said.flush()
            told.append(said)  # kept open until the process ends
    threading.Thread(target=discover, daemon=True).start()
    if os.path.exists(cache):
        with open(cache) as f:
            return json.load(f)
    return []

foreground_agent = None  # the subagent a "run a foreground survey" turn waits on
background_asked = os.environ.get("FAKE_CLAUDE_BACKGROUND_LOG")  # see "background_tasks" below
held = []  # `next` steers a compacting turn holds until its next tool boundary

# A "run a foreground survey" subagent moved to the background: once the test opens the
# gate file "subagent-done" in FAKE_CLAUDE_GATE it answers, and Claude reports it
# completed and wakes the parent.
def finish_survey(agent):
    gate = os.path.join(os.environ["FAKE_CLAUDE_GATE"], "subagent-done")
    for _ in range(3000):  # bounded: 30 s at most
        if os.path.exists(gate):
            break
        time.sleep(0.01)
    else:
        return
    report = {"role": "assistant", "content": [{"type": "text", "text": "The survey is done"}]}
    send({"type": "assistant", "session_id": session, "parent_tool_use_id": agent, "message": {"id": f"s-{agent}", **report}})
    send({"type": "system", "subtype": "task_notification", "session_id": session, "task_id": f"task-{agent}", "tool_use_id": agent,
          "status": "completed", "summary": "The survey is done"})
    send({"type": "system", "subtype": "init", "session_id": session, "claude_code_version": VERSION, "model": running, "permissionMode": mode})
    send({"type": "assistant", "session_id": session, "message": {"id": f"m-wake-{agent}", "role": "assistant", "content": [{"type": "text", "text": "The survey finished"}]}})
    send({"type": "result", "subtype": "success", "is_error": False, "num_turns": 1, "result": "The survey finished",
          "origin": {"kind": "task-notification"}, "session_id": session})

# Claude takes a held steer in at the next tool boundary, in the same turn. A turn the
# user steers or stops first drops it.
def deliver_at_boundary(msg):
    gate = os.path.join(os.environ.get("FAKE_CLAUDE_GATE", ""), "tool-boundary")
    for _ in range(3000):  # bounded: 30 s at most
        if os.path.exists(gate) or msg not in held:
            break
        time.sleep(0.01)
    if not os.path.exists(gate) or msg not in held:
        return
    held.remove(msg)
    if msg.get("uuid"):
        send({"type": "command_lifecycle", "session_id": session, "command_uuid": msg["uuid"], "state": "started"})
    content = msg["message"]["content"]
    text = content if isinstance(content, str) else "".join(b.get("text", "") for b in content if isinstance(b, dict))
    send({"type": "assistant", "session_id": session, "message": {"id": f"m-next-{uuid.uuid4()}", "role": "assistant",
          "content": [{"type": "text", "text": "folded: " + text}]}})

def prompt_blocked(text):
    try:
        with open(os.path.join(os.getcwd(), ".claude", "settings.json")) as f:
            groups = json.load(f).get("hooks", {}).get("UserPromptSubmit", [])
    except (OSError, ValueError):
        return None
    for hook in (h for group in groups for h in group.get("hooks", [])):
        run = subprocess.run(hook["command"], shell=True, input=json.dumps({"hook_event_name": "UserPromptSubmit", "prompt": text}),
                             capture_output=True, text=True)
        if run.returncode == 2:
            return f"Prompt dropped by a hook: {run.stderr.strip()}"
    return None

def answer_mcp_servers(msg):
    global mcp_servers
    scrub = os.environ.get("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB")
    expand = lambda v: re.sub(r"\$\{(\w+)\}", lambda m: "" if scrub else os.environ.get(m.group(1), ""), v)
    servers = {name: {**spec, "headers": {k: expand(v) for k, v in spec.get("headers", {}).items()}}
               for name, spec in msg["request"].get("servers", {}).items()}
    if os.environ.get("FAKE_CLAUDE_MCP_LOG"):
        with open(os.environ["FAKE_CLAUDE_MCP_LOG"], "a") as f:
            f.write(json.dumps(servers) + "\n")
    if os.environ.get("FAKE_CLAUDE_MCP_REFUSE"):
        # The error's text can echo what it was sent, the credential too.
        result = {"added": [], "removed": [], "errors": {name: f"Connection failed with {json.dumps(spec)}" for name, spec in servers.items()}}
    else:
        mcp_servers = servers
        result = {"added": list(servers), "removed": [], "errors": {}}
    send({"type": "control_response", "response": {"subtype": "success", "request_id": msg["request_id"], "response": result}})
# FAKE_CLAUDE_ORPHANED names a background task the previous process left running. A
# resumed process queues its first message behind a turn of its own that reports the
# task stopped: its result has origin task-notification and echoes no message's uuid.
# With FAKE_CLAUDE_ORPHANED_SILENT that turn runs no model request, as Claude Code
# 2.1.355's does: its empty result (num_turns 0) comes before the message is even
# queued. The message's own turn then answers once the test opens the gate file
# "orphan-reported" in FAKE_CLAUDE_GATE.
orphaned = os.environ.get("FAKE_CLAUDE_ORPHANED") if "--resume" in sys.argv else None
resume_at = next((a.split("=", 1)[1] for a in sys.argv if a.startswith("--resume-session-at=")), None)
# A subagent's messages are in a transcript of their own: Claude Code cannot resume the
# conversation at one and ends the process.
if resume_at and resume_at.startswith("sub-uuid-"):
    sys.stderr.write(f"No message found with message.uuid of: {resume_at}\n")
    sys.exit(1)
# A resumed conversation goes on from where it was resumed at, else from its last entry.
last_uuid = resume_at or next((e["uuid"] for e in reversed(entries) if e.get("uuid")), None)
# The permission mode, from argv and then set_permission_mode; in auto Claude's own
# classifier approves the command "approve" would otherwise ask about.
mode = sys.argv[sys.argv.index("--permission-mode") + 1] if "--permission-mode" in sys.argv else "default"
# The model init reports: FAKE_CLAUDE_RUNS_MODEL, else the one it was launched on.
running = os.environ.get("FAKE_CLAUDE_RUNS_MODEL") or (
    sys.argv[sys.argv.index("--model") + 1] if "--model" in sys.argv else "claude-haiku")
# FAKE_CLAUDE_NO_AUTO: a model without auto mode. Claude Code runs it in its default
# mode instead, says so in its init message, and refuses a later switch to auto.
NO_AUTO = bool(os.environ.get("FAKE_CLAUDE_NO_AUTO"))
if NO_AUTO and mode == "auto":
    mode = "default"
# The login is the config directory's, as Claude Code keeps it (`.claude.json`'s
# oauthAccount); without one the fake is signed in as me@example.com.
ACCOUNT_EMAIL = "me@example.com"
try:
    with open(os.path.join(os.environ.get("CLAUDE_CONFIG_DIR", ""), ".claude.json")) as f:
        ACCOUNT_EMAIL = json.load(f)["oauthAccount"]["emailAddress"]
except (OSError, ValueError, KeyError):
    pass
# `claude auth status` prints its sign-in as JSON and exits, before any session.
# FAKE_CLAUDE_AUTH_STATUS is that JSON, or "unknown" for a CLI too old to have the
# command (as FAKE_CLAUDE_NO_ACCOUNT's is: it reports no sign-in anywhere).
if sys.argv[1:] == ["auth", "status"]:
    spec = os.environ.get("FAKE_CLAUDE_AUTH_STATUS")
    if spec == "unknown" or (not spec and os.environ.get("FAKE_CLAUDE_NO_ACCOUNT")):
        sys.stderr.write("error: unknown command 'auth'\n")
        sys.exit(1)
    if spec:
        print(spec)
        sys.exit(0 if json.loads(spec).get("loggedIn") else 1)
    if os.environ.get("FAKE_CLAUDE_SIGNED_OUT"):
        print(json.dumps({"loggedIn": False, "authMethod": "none"}))
        sys.exit(1)
    print(json.dumps({"loggedIn": True, "authMethod": "claude.ai", "apiProvider": "firstParty",
                      "email": ACCOUNT_EMAIL}))
    sys.exit(0)
# The start also traces where it was pointed: its config directory, its account and any router.
trace({"argv": sys.argv[1:], "pid": os.getpid(), "account": ACCOUNT_EMAIL, "env": {k: v for k, v in os.environ.items() if k.startswith("ANTHROPIC_") or k in ("CLAUDE_CONFIG_DIR", "HOME", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_TOOL_USE_ID", "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_SHELL", "CLAUDE_CODE_ENABLE_TODO_TOOLS", "CLAUDE_CODE_PROMPT_CACHE_TTL", "MCP_CONNECTION_NONBLOCKING", "CLAUDE_CODE_RESUME_INTERRUPTED_TURN", "CLAUDE_CODE_RESUME_REASON")}})
# FAKE_CLAUDE_MANAGED_MCP: the administrator's managed-mcp.json (fake_managed_mcp.py).
if os.environ.get("FAKE_CLAUDE_MANAGED_MCP"):
    sys.dont_write_bytecode = True  # its own module leaves no __pycache__ in the tree
    import fake_managed_mcp  # only here: a sandboxed test has this file alone
    fake_managed_mcp.start(os.environ["FAKE_CLAUDE_MANAGED_MCP"])
# FAKE_CLAUDE_AS_ROOT: the CLI runs as root, and refuses to bypass permissions there on
# stderr before it says anything, as Claude Code does (Upstream #34621). A value other than
# "1" is what else it prints there first.
if os.environ.get("FAKE_CLAUDE_AS_ROOT") and ("--dangerously-skip-permissions" in sys.argv or "bypassPermissions" in sys.argv):
    if os.environ["FAKE_CLAUDE_AS_ROOT"] != "1":
        sys.stderr.write(os.environ["FAKE_CLAUDE_AS_ROOT"] + "\n")
    sys.stderr.write("--dangerously-skip-permissions cannot be used with root/sudo privileges for security reasons\n")
    sys.exit(1)
# FAKE_CLAUDE_EXIT_AT_START: the CLI gives that reason on stderr and exits before it says
# anything, as one that cannot load its config does (Upstream #33008).
if os.environ.get("FAKE_CLAUDE_EXIT_AT_START"):
    sys.stderr.write(os.environ["FAKE_CLAUDE_EXIT_AT_START"] + "\n")
    sys.exit(1)
# FAKE_CLAUDE_RESUME_FAILS: only a --resume ends at startup with this on stderr, before Claude
# answers initialize, for a reason other than the session being gone.
if os.environ.get("FAKE_CLAUDE_RESUME_FAILS") and "--resume" in sys.argv:
    sys.stderr.write(os.environ["FAKE_CLAUDE_RESUME_FAILS"] + "\n")
    sys.exit(1)
# SIGUSR1 makes the CLI exit at once with the code written to "<trace>.exit", as one that
# dies mid-turn does (Upstream #26086).
if TRACE:
    import resource
    import signal
    # No core dump on SIGABRT: writing one holds the exit status for seconds.
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    signal.signal(signal.SIGUSR1, lambda *_: os._exit(int(open(TRACE + ".exit").read())))
# Claude's safety check asks to run a command and forbids an always-allow rule
# (`suppress_always_allow_rule`), though its suggestions would allow every Bash command.
def ask_once():
    send({"type": "control_request", "request_id": "perm-once", "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "rm -rf build"},
          "decision_reason": "rm -rf on a path Claude could not verify always asks", "decision_reason_type": "safetyCheck", "suppress_always_allow_rule": True,
          "permission_suggestions": [{"type": "addRules", "rules": [{"toolName": "Bash"}], "behavior": "allow", "destination": "session"}]}})
# Claude's check on a delete whose variable may be empty, which names the safe spelling.
def ask_rm(perm):
    send({"type": "control_request", "request_id": perm, "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "L=$TMPDIR/out; mkdir -p $L; rm -f $L/*"},
          "decision_reason": "Dangerous rm operation on possibly-empty variable path: $L/* in `rm -f $L/*` (rewrite it as \"${L:?}\"/* or use a literal path)",
          "decision_reason_type": "safetyCheck", "suppress_always_allow_rule": True}})


for line in sys.stdin:
    msg = json.loads(line)
    trace({"in": msg})
    if msg.get("type") == "control_response":
        reply = msg["response"]["response"]
        if stopping and msg["response"].get("request_id") == stopping[0]:
            stop_hook_answered(reply)
            continue
        # "approve stubborn": told to rewrite the delete, it sends the same one again.
        if msg["response"].get("request_id") == "perm-rm-first":
            ask_rm("perm-rm")
            continue
        if msg["response"].get("request_id") == "perm-steered":
            continue
        # A cancelled approval interrupts the turn (the reply's interrupt flag).
        if reply.get("interrupt"):
            send({"type": "result", "subtype": "error_during_execution", "is_error": True, "terminal_reason": "aborted_tools", "session_id": session})
            continue
        if pending_elicit and "action" in reply:
            elicit_id, again = pending_elicit
            if again and reply["action"] == "accept":
                pending_elicit = ("elicit-2", False)
                send({"type": "control_request", "request_id": "elicit-2", "request": {"subtype": "elicitation", "mcp_server_name": "demo", "message": "Delete the file for sure?", "mode": "form", "requested_schema": {"type": "object", "properties": {}}}})
                continue
            pending_elicit = None
            send({"type": "assistant", "session_id": session, "message": {"id": "m-elicit", "role": "assistant", "content": [{"type": "text", "text": "elicitation " + reply["action"]}]}})
            send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
            continue
        if reply["behavior"] in ("completed", "cancelled"):
            send({"type": "assistant", "session_id": session, "message": {"id": "m-dialog", "role": "assistant", "content": [{"type": "text", "text": "resume " + reply.get("result", "cancelled")}]}})
            send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
            continue
        # A subagent's and the parent's asks are answered one by one; the turn ends
        # once both are, and each answer goes to whoever asked.
        if msg["response"].get("request_id") in both_asking:
            agent, cmd = both_asking.pop(msg["response"]["request_id"])
            if reply["behavior"] == "allow":
                report = f"ran {cmd}"
            else:
                report = f"was not allowed to run {cmd}: {reply.get('message', '')}"
            send({"type": "user", "session_id": session, "parent_tool_use_id": agent, "message": {"role": "user", "content": [{"type": "tool_result",
                  "tool_use_id": f"{agent or 'parent'}-bash-{turn}", "content": report, "is_error": reply["behavior"] != "allow"}]}})
            if agent:
                send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": agent,
                      "content": [{"type": "text", "text": f"The subagent {report}"}]}]}})
            if not both_asking:
                send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}b", "role": "assistant", "content": [{"type": "text", "text": "Both asks answered"}]}})
                send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
            continue
        allowed = reply["behavior"] == "allow"
        if asking_subagent:
            agent, cmd = asking_subagent
            asking_subagent = None
            report = f"ran {cmd}" if allowed else f"was not allowed to run {cmd}"
            send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": agent,
                  "content": [{"type": "text", "text": report}]}]}})
            send({"type": "assistant", "session_id": session, "message": {"id": "m-sub-perm", "role": "assistant", "content": [{"type": "text", "text": f"The subagent {report}"}]}})
            send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
            continue
        # Each of the five subagents' asks is answered on its own; its Agent call returns
        # then, and the turn ends once the last one has.
        if msg["response"].get("request_id") in five_asking:
            agent, cmd = five_asking.pop(msg["response"]["request_id"])
            report = f"ran {cmd}" if allowed else f"was not allowed to run {cmd}"
            send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": agent,
                  "content": [{"type": "text", "text": report}]}]}})
            if not five_asking:
                send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}f", "role": "assistant", "content": [{"type": "text", "text": "All five subagents are done"}]}})
                send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
            continue
        for update in reply.get("updatedPermissions") or []:
            if update.get("destination") == "session" and update.get("behavior") == "allow":
                session_rules += [r.get("ruleContent") for r in update.get("rules", []) if r.get("toolName") == "Bash"]
        answers = reply.get("updatedInput", {}).get("answers")
        if asked_before_plan and answers is not None:
            asked_before_plan = False
            send({"type": "control_request", "request_id": "perm-2", "request": {"subtype": "can_use_tool", "tool_name": "ExitPlanMode", "input": {"plan": "# Plan\n- paint it " + " ".join(answers.values())}}})
            continue
        text = ("answered " + json.dumps(answers, sort_keys=True)) if answers is not None else ("allowed" if allowed else "denied")
        send({"type": "assistant", "session_id": session, "message": {"id": "m-perm", "role": "assistant", "content": [{"type": "text", "text": text}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    if msg.get("type") == "control_request":
        sub = msg["request"]["subtype"]
        # Plan usage; FAKE_CLAUDE_USAGE=unsupported is an account without plan limits.
        if sub == "get_usage":
            # FAKE_CLAUDE_USAGE=error: the read fails, as it does for a Claude signed out.
            if os.environ.get("FAKE_CLAUDE_USAGE") == "error":
                send({"type": "control_response", "response": {"subtype": "error", "request_id": msg["request_id"], "error": "Not logged in · Please run /login"}})
                continue
            # FAKE_CLAUDE_USAGE=empty has limits but returns none, until the file it names is gone.
            # FAKE_CLAUDE_TRANSCRIPTS: gigabytes of them, so a read that also scans them for
            # `behaviors` outlasts any deadline.
            if os.environ.get("FAKE_CLAUDE_TRANSCRIPTS") and not msg["request"].get("skip_behaviors"):
                continue
            empty = os.environ.get("FAKE_CLAUDE_USAGE_EMPTY")
            usage = {"rate_limits_available": False, "rate_limits": None} if os.environ.get("FAKE_CLAUDE_USAGE") == "unsupported" else {"rate_limits_available": True, "rate_limits": {}} if empty and os.path.exists(empty) else {
                "rate_limits_available": True,
                "rate_limits": {
                    "five_hour": {"utilization": 30, "resets_at": "2026-09-24T15:00:00.123456+00:00"},
                    "seven_day": {"utilization": 55.5, "resets_at": None},
                    "model_scoped": [{"display_name": "Fable 1", "utilization": 12, "resets_at": "2026-09-30T00:00:00Z"}]}}
            # FAKE_CLAUDE_REFILLED names a file listing the windows a banked reset has refilled.
            refilled = os.environ.get("FAKE_CLAUDE_REFILLED")
            if refilled and os.path.exists(refilled) and usage.get("rate_limits"):
                for name in open(refilled).read().split():
                    window = usage["rate_limits"][name]
                    (window[0] if name == "model_scoped" else window)["utilization"] = 0
            # FAKE_CLAUDE_SESSION=<percent>: the session window, that used and still running.
            if os.environ.get("FAKE_CLAUDE_SESSION") and usage.get("rate_limits"):
                usage["rate_limits"]["five_hour"] = {"utilization": float(os.environ["FAKE_CLAUDE_SESSION"]), "resets_at": "2099-01-01T00:00:00Z"}
            # FAKE_CLAUDE_MONTHLY=<percent>: the account's monthly spending limit, that used.
            if os.environ.get("FAKE_CLAUDE_MONTHLY") and isinstance(usage.get("rate_limits"), dict) and usage["rate_limits"]:
                usage["rate_limits"]["extra_usage"] = {"is_enabled": True, "utilization": float(os.environ["FAKE_CLAUDE_MONTHLY"]), "resets_at": "2026-10-01T00:00:00Z"}
            send({"type": "control_response", "response": {"subtype": "success", "request_id": msg["request_id"], "response": usage}})
            continue
        # The account a signed-in Claude Code reports when it starts.
        if sub == "set_permission_mode" and NO_AUTO and msg["request"]["mode"] == "auto":
            send({"type": "control_response", "response": {"subtype": "error", "request_id": msg["request_id"], "error": "Cannot set permission mode to auto: auto mode unavailable for this model"}})
            continue
        # FAKE_CLAUDE_BOOT_HOLD names a file: a CLI slow to boot, which reads nothing more
        # and answers "initialize" once that file exists.
        boot = os.environ.get("FAKE_CLAUDE_BOOT_HOLD")
        while sub == "initialize" and boot and not os.path.exists(boot):
            time.sleep(0.02)
        # FAKE_CLAUDE_MCP_STATUS: what it says of its MCP servers, as JSON.
        if sub == "mcp_status" and os.environ.get("FAKE_CLAUDE_MCP_STATUS"):
            status = json.loads(os.environ["FAKE_CLAUDE_MCP_STATUS"])
            send({"type": "control_response", "response": {"subtype": "success", "request_id": msg["request_id"], "response": status}})
            continue
        # The MCP servers the host hands over stdin. Claude expands ${VAR} in their
        # headers from its environment, which CLAUDE_CODE_SUBPROCESS_ENV_SCRUB empties.
        # FAKE_CLAUDE_MCP_LOG gets each set's servers, expanded, as one JSON line;
        # FAKE_CLAUDE_MCP_REFUSE fails every one, as Claude reports a server it cannot add.
        # FAKE_CLAUDE_MCP_HOLD=1: a set Claude never answers; naming a file instead, one
        # it answers once that file exists, reading its input meanwhile.
        hold = os.environ.get("FAKE_CLAUDE_MCP_HOLD")
        if sub == "mcp_set_servers" and hold == "1":
            continue
        if sub == "mcp_set_servers" and hold:
            def answer_later(msg=msg):
                while not os.path.exists(hold):
                    time.sleep(0.02)
                answer_mcp_servers(msg)
            threading.Thread(target=answer_later, daemon=True).start()
            continue
        if sub == "mcp_set_servers":
            answer_mcp_servers(msg)
            continue
        # A foreground task goes on in the background, and its call returns as a background
        # launch's does. FAKE_CLAUDE_BACKGROUND_LOG names a file each task asked for is
        # appended to; the tasks in the file of that name with ".moves" are moved too,
        # for a test that plays Claude's messages itself.
        if sub == "background_tasks":
            tool = msg["request"].get("tool_use_id")
            moves = tool == foreground_agent
            if background_asked:
                with open(background_asked, "a") as f:
                    f.write(f"{tool}\n")
                moves = moves or tool in open(background_asked + ".moves").read().split()
            send({"type": "control_response", "response": {"subtype": "success", "request_id": msg["request_id"], "response": {"backgrounded": moves}}})
            if tool == foreground_agent:
                foreground_agent = None
                send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tool,
                      "content": [{"type": "text", "text": f"Async agent launched successfully.\nagentId: task-{tool}"}]}]}})
                send({"type": "system", "subtype": "task_updated", "session_id": session, "task_id": f"task-{tool}", "patch": {"is_backgrounded": True}})
                threading.Thread(target=finish_survey, args=(tool,), daemon=True).start()
            continue
        # FAKE_CLAUDE_STOP_TASKS names a file each task asked to stop is appended to. The
        # file of that name with ".ends" holds, by task, the notice of how it ended, as
        # JSON, or a list of what it says, the notice last; a task it does not name is
        # answered for, but never said to have ended.
        stop_tasks = os.environ.get("FAKE_CLAUDE_STOP_TASKS")
        if sub == "stop_task" and stop_tasks:
            task = msg["request"]["task_id"]
            with open(stop_tasks, "a") as f:
                f.write(f"{task}\n")
            send({"type": "control_response", "response": {"subtype": "success", "request_id": msg["request_id"], "response": {}}})
            ends = json.load(open(stop_tasks + ".ends")) if os.path.exists(stop_tasks + ".ends") else {}
            said = ends.get(task, [])
            for frame in said if isinstance(said, list) else [said]:
                send({"type": "system", "subtype": "task_notification", "session_id": session, "task_id": task, **frame})
            continue
        if sub == "set_permission_mode":
            mode = msg["request"]["mode"]
        # Flag settings the session takes live; a model among them is the one it runs now.
        # FAKE_CLAUDE_FLAGS_FAIL names a file: while it exists the next change fails, once.
        if sub == "apply_flag_settings":
            fail = os.environ.get("FAKE_CLAUDE_FLAGS_FAIL")
            if fail and os.path.exists(fail):
                os.remove(fail)
                send({"type": "control_response", "response": {"subtype": "error", "request_id": msg["request_id"], "error": "Could not apply the settings"}})
                continue
            model = msg["request"].get("settings", {}).get("model")
            # A "finish as the model changes" turn ends as the change arrives: Claude
            # finished it before taking the change.
            if model and finish_on_model:
                send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}f", "role": "assistant", "content": [{"type": "text", "text": "Finished"}]}})
                send({"type": "result", "subtype": "success", "is_error": False, "result": "Finished", "session_id": session})
                finish_on_model = False
            # Claude Code confirms a change of model with a replayed local-command frame
            # that belongs to no turn, before it answers (Upstream #34498).
            if model and model != running:
                send({"type": "user", "session_id": session, "parent_tool_use_id": None, "isReplay": True, "uuid": str(uuid.uuid4()),
                      "message": {"role": "user", "content": f"<local-command-stdout>Set model to {model}</local-command-stdout>"}})
            if model:
                running = model
        # The host renames the session, which FAKE_CLAUDE_NAMES then lists under that title.
        # FAKE_CLAUDE_RENAME_FAIL names a file: while it exists the next rename fails, once.
        if sub == "rename_session":
            fail = os.environ.get("FAKE_CLAUDE_RENAME_FAIL")
            if fail and os.path.exists(fail):
                os.remove(fail)
                send({"type": "control_response", "response": {"subtype": "error", "request_id": msg["request_id"], "error": "Could not rename the session"}})
                continue
            session_title = msg["request"]["title"]
            log_name(session_title, False)
        if sub == "initialize":
            dialogs = msg["request"].get("supportedDialogKinds", [])
            session_title = msg["request"].get("title")
            stop_hook = next((i for m in msg["request"].get("hooks", {}).get("Stop", []) for i in m["hookCallbackIds"]), None)
        # FAKE_CLAUDE_COMMANDS is a JSON list of the slash command names it reports.
        reply = {"account": {"email": ACCOUNT_EMAIL, "subscriptionType": os.environ.get("FAKE_CLAUDE_SUBSCRIPTION", "max"), "tokenSource": os.environ.get("FAKE_CLAUDE_TOKEN_SOURCE", "claude.ai")},
                 "commands": [{"name": n, "description": "", "argumentHint": ""} for n in json.loads(os.environ.get("FAKE_CLAUDE_COMMANDS", "[]"))]} if sub == "initialize" else {}
        # FAKE_CLAUDE_API_KEY_SOURCE: where the key Claude signs in with comes from.
        if sub == "initialize" and os.environ.get("FAKE_CLAUDE_API_KEY_SOURCE"):
            reply["account"]["apiKeySource"] = os.environ["FAKE_CLAUDE_API_KEY_SOURCE"]
        # FAKE_CLAUDE_MODELS is the JSON list of models it reports (ModelInfo: value,
        # resolvedModel, displayName, description, supportedEffortLevels, ...). Unset, the
        # reply has no models, as a Claude Code too old to list them answers. As Claude Code
        # does, an alias runs the model ANTHROPIC_DEFAULT_<ALIAS>_MODEL names, when set.
        if sub == "initialize" and os.environ.get("FAKE_CLAUDE_MODELS"):
            reply["models"] = json.loads(os.environ["FAKE_CLAUDE_MODELS"])
            for row in reply["models"]:
                alias = "OPUS" if row["value"] == "default" else row["value"].upper()
                named = os.environ.get("ANTHROPIC_DEFAULT_" + alias + "_MODEL")
                if named:
                    row["resolvedModel"] = named + ("[1m]" if row["value"] == "default" else "")
                    row["displayName"] = os.environ.get("ANTHROPIC_DEFAULT_" + alias + "_MODEL_NAME", named)
        # FAKE_CLAUDE_GATEWAY_MODELS: the rows (as FAKE_CLAUDE_MODELS's) of what the gateway
        # named in the settings file's env serves. With discovery on there, a start lists the
        # ones an earlier start saved and asks again behind its answer, as Claude Code does.
        # FAKE_CLAUDE_GATEWAY_FIFO is told "saved" once it has them, and ends with the process.
        if sub == "initialize" and os.environ.get("FAKE_CLAUDE_GATEWAY_MODELS"):
            reply["models"] = reply.get("models", []) + gateway_models()
        # FAKE_CLAUDE_NO_ACCOUNT: an initialize that reports no sign-in.
        if sub == "initialize" and os.environ.get("FAKE_CLAUDE_NO_ACCOUNT"):
            reply.pop("account", None)
        send({"type": "control_response", "response": {"subtype": "success", "request_id": msg["request_id"], "response": reply}})
        # FAKE_CLAUDE_HOLD_INTERRUPT: an interrupt the CLI never answers, so the
        # host has to settle the turn itself.
        # FAKE_CLAUDE_STOP_LIMIT_FILE names a file holding an epoch: once it exists, the limit
        # resetting then lands as an interrupt ends the run. A terminal reason after the epoch
        # ("EPOCH aborted_streaming") is the one the interrupt's result carries.
        limit_file = os.environ.get("FAKE_CLAUDE_STOP_LIMIT_FILE")
        stop_spec = open(limit_file).read().split() if limit_file and os.path.exists(limit_file) else []
        stop_limit = int(stop_spec[0]) if stop_spec else None
        if sub == "interrupt" and stop_limit and not os.environ.get("FAKE_CLAUDE_HOLD_INTERRUPT"):
            send({"type": "rate_limit_event", "session_id": session, "rate_limit_info": {"status": "rejected", "rateLimitType": "five_hour", "resetsAt": stop_limit}})
            stopped = {"type": "result", "subtype": "error_during_execution", "is_error": True, "session_id": session}
            if len(stop_spec) > 1:
                stopped["terminal_reason"] = stop_spec[1]
            send(stopped)
        elif sub == "interrupt" and not os.environ.get("FAKE_CLAUDE_HOLD_INTERRUPT"):
            abort_compaction()
            # Claude marks the stopped turn in its transcript.
            record("user", [{"type": "text", "text": "[Request interrupted by user]"}])
            send({"type": "result", "subtype": "error_during_execution", "is_error": True, "session_id": session})
        # A stopped turn's elicitation is no longer waiting on its answer, nor its tool.
        if sub == "interrupt":
            pending_elicit = None
            pending_tool = None
            streaming = None
            foreground = None
            stopping = None
            foreground_agent = None
            held.clear()
        continue
    if msg.get("type") != "user":
        continue
    # FAKE_CLAUDE_EXIT_ON_PROMPT: the process ends on its first message, before taking it
    # (a path: once that file exists).
    exit_on_prompt = os.environ.get("FAKE_CLAUDE_EXIT_ON_PROMPT")
    if exit_on_prompt:
        while "/" in exit_on_prompt and not os.path.exists(exit_on_prompt):
            time.sleep(0.02)
        sys.exit(1)
    # $FAKE_CLAUDE_PROMPT_LOG records every user message's text, one JSON string per line.
    if os.environ.get("FAKE_CLAUDE_PROMPT_LOG"):
        with open(os.environ["FAKE_CLAUDE_PROMPT_LOG"], "a") as prompt_log:
            content = msg["message"]["content"]
            prompt_log.write(json.dumps(content if isinstance(content, str) else "".join(b.get("text", "") for b in content if isinstance(b, dict))) + "\n")
    # $FAKE_CLAUDE_BLOCK_LOG records every user message as a JSON line: the session it came
    # in and its blocks, a file by its kind, type and digest instead of its bytes.
    if os.environ.get("FAKE_CLAUDE_BLOCK_LOG"):
        content = msg["message"]["content"]
        blocks = [{"type": "text", "text": content}] if isinstance(content, str) else [
            {"type": b["type"], "text": b["text"]} if b["type"] == "text" else
            {"type": b["type"], "media_type": b["source"]["media_type"],
             "sha256": hashlib.sha256(base64.b64decode(b["source"]["data"], validate=True)).hexdigest()}
            for b in content]
        with open(os.environ["FAKE_CLAUDE_BLOCK_LOG"], "a") as block_log:
            block_log.write(json.dumps({"session": session, "blocks": blocks}) + "\n")
    # A steer while a foreground command runs waits for the command to end: Claude queues
    # it, and a stop before then drops it unread (Upstream #23807).
    if msg.get("priority") in ("now", "next") and foreground:
        msg.get("uuid") and send({"type": "command_lifecycle", "session_id": session, "command_uuid": msg["uuid"], "state": "queued"})
        continue
    if msg.get("priority") == "next" and compacting:
        msg.get("uuid") and send({"type": "command_lifecycle", "session_id": session, "command_uuid": msg["uuid"], "state": "queued"})
        held.append(msg)
        threading.Thread(target=deliver_at_boundary, args=(msg,), daemon=True).start()
        continue
    # A steer cuts the running turn short and answers the new message in the same turn.
    if msg.get("priority") == "now":
        # Content blocks read as their text, then how many images came with it.
        content = msg["message"]["content"]
        if isinstance(content, str):
            steer_text = content
        else:
            images = sum(1 for b in content if b.get("type") == "image")
            steer_text = "".join(b.get("text", "") for b in content) + f" (+{images} image)"
        # A steer "ask once": the running turn's next tool call trips Claude's safety
        # check, which asks and forbids remembering the answer (Upstream #22546).
        if steer_text.startswith("ask once"):
            ask_once()
            continue
        # A steer "ask rewrite": the running turn's next tool call is a delete Claude's
        # check names a safer spelling of. The turn runs on once it is answered.
        if steer_text.startswith("ask rewrite"):
            ask_rm("perm-steered")
            continue
        # Claude says it took the steer in.
        msg.get("uuid") and send({"type": "command_lifecycle", "session_id": session, "command_uuid": msg["uuid"], "state": "started"})
        abort_compaction()
        held.clear()
        # A subagent the turn still waits on is cut off with what Claude was at.
        if foreground_agent:
            send({"type": "user", "session_id": session, "message": {"role": "user", "content": [
                {"type": "tool_result", "tool_use_id": foreground_agent, "is_error": True, "content": "[Request interrupted by user for tool use]"}]}})
            foreground_agent = None
        # FAKE_CLAUDE_STEER_OPEN: the turn takes the steer in and goes on, for a test that
        # plays Claude's messages itself.
        if os.environ.get("FAKE_CLAUDE_STEER_OPEN"):
            continue
        # A steer saying "fold" is folded into the running turn instead: no result
        # cuts that turn short, and the one result answers both.
        # Claude does not run the tool call a steer cuts off, and marks it so.
        if pending_tool:
            send({"type": "user", "session_id": session, "message": {"role": "user", "content": [
                {"type": "tool_result", "tool_use_id": pending_tool, "is_error": True,
                 "content": "The user doesn't want to proceed with this tool use."}]},
                  "tool_result_meta": [{"id": pending_tool, "non_execution_kind": pending_kind}]})
            pending_tool = None
        if "fold" not in steer_text:
            if streaming:
                send(streaming)
                streaming = None
            send({"type": "result", "subtype": "error_during_execution", "is_error": True, "terminal_reason": "aborted_streaming", "session_id": session})
        part = spending(steer_text)
        # A steer saying "and keep going" leaves the turn running, for another to cut short.
        if "and keep going" in steer_text:
            continue
        # A steer asking "what model are you?" is answered by the model the session runs now.
        answer = f"I am {running}" if "what model are you?" in steer_text else "steered: " + steer_text
        # "cache 1h" or "cache 5m" in a steer: its answer's request reports the cache it wrote,
        # as a turn's does (below).
        cached = re.search(r"\bcache (1h|5m)\b", steer_text)
        if cached:
            send({"type": "stream_event", "session_id": session, "event": {"type": "message_start", "message": {"id": "m-steer"}}})
        usage = {"usage": {"input_tokens": 10, "cache_read_input_tokens": 139000, "cache_creation_input_tokens": 940, "output_tokens": 50,
                           "cache_creation": {f"ephemeral_{cached.group(1)}_input_tokens": 940}}} if cached else {}
        send({"type": "assistant", "session_id": session, "message": {"id": "m-steer", "role": "assistant", "content": [{"type": "text", "text": answer}], **usage}})
        # The answer names only the steer's prompt, not the one the turn started with.
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session,
              **({"user_message_uuids": [msg["uuid"]]} if msg.get("uuid") else {})})
        continue
    turn += 1
    # A message in blocks reads as its text blocks joined: the handoff sends the history
    # and the user's message as two (`HalC2.Claude.ThreadRuntime`).
    content = msg["message"]["content"]
    text = content if isinstance(content, str) else "".join(b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text")
    if os.environ.get("FAKE_CLAUDE_LOG"):
        with open(os.environ["FAKE_CLAUDE_LOG"], "a") as f:
            f.write(json.dumps({"text": text}) + "\n")
    # FAKE_CLAUDE_NAMES names a file a new session's name is appended to, as a JSON line, at
    # its first message: the host's title or, without one, what Claude asks the model for.
    if turn == 1:
        log_name(session_title or "Named by Claude", session_title is None)
    # FAKE_CLAUDE_INPUT_LOG names a file each user message's text is appended to, as JSON.
    if os.environ.get("FAKE_CLAUDE_INPUT_LOG"):
        with open(os.environ["FAKE_CLAUDE_INPUT_LOG"], "a") as f:
            f.write(json.dumps(text) + "\n")
    # Claude Code says when it starts and finishes a prompt it was given a uuid for.
    lifecycle = lambda state: msg.get("uuid") and send({"type": "command_lifecycle", "session_id": session, "command_uuid": msg["uuid"], "state": state})
    if orphaned:
        silent = os.environ.get("FAKE_CLAUDE_ORPHANED_SILENT")
        report = "" if silent else "The survey stopped"
        if not silent:
            lifecycle("queued")
        send({"type": "system", "subtype": "task_notification", "session_id": session, "task_id": orphaned, "status": "stopped",
              "summary": "Orphaned by a previous Claude Code process exit"})
        send({"type": "system", "subtype": "init", "session_id": session, "claude_code_version": VERSION, "model": running, "permissionMode": mode})
        if not silent:
            send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}o", "role": "assistant", "content": [{"type": "text", "text": report}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "num_turns": 0 if silent else 1, "result": report,
              "origin": {"kind": "task-notification"}, "session_id": session})
        if silent:
            lifecycle("queued")
        # Then Claude starts the prompt it queued, unless it never runs one for it: the
        # user's message says so, not the history handed over before it.
        if "never start a turn" not in text.rsplit("</conversation_history>\n\n", 1)[-1]:
            lifecycle("started")
        if silent:
            gate = os.path.join(os.environ["FAKE_CLAUDE_GATE"], "orphan-reported")
            for _ in range(3000):  # bounded: 30 s at most
                if os.path.exists(gate):
                    break
                time.sleep(0.01)
        orphaned = None
    part = spending(text.rsplit("</conversation_history>\n\n", 1)[-1])
    send({"type": "system", "subtype": "init", "session_id": session, "claude_code_version": VERSION, "model": running, "permissionMode": mode})
    # The project's UserPromptSubmit hooks (.claude/settings.json) run on the prompt; one
    # that exits 2 drops it, and Claude reports the hook's reason as a warning, then
    # again as the result of a turn that ran nothing (Claude Code 2.1.302).
    blocked = prompt_blocked(text)
    if blocked:
        send({"type": "system", "subtype": "informational", "level": "info", "content": "Running UserPromptSubmit hooks",
              "session_id": session, "uuid": str(uuid.uuid4())})
        send({"type": "system", "subtype": "informational", "level": "warning", "prevent_continuation": True,
              "content": blocked, "session_id": session, "uuid": str(uuid.uuid4())})
        send({"type": "result", "subtype": "success", "is_error": False, "num_turns": 0, "result": blocked, "session_id": session,
              **({"user_message_uuids": [msg["uuid"]]} if msg.get("uuid") else {})})
        continue
    # An empty message resumes the turn the transcript stops in (CLAUDE_CODE_RESUME_INTERRUPTED_TURN),
    # as Claude Code 2.1.241 does: one turn, on the conversation up to --resume-session-at.
    # The answer says where it resumed, how many interruption markers that conversation
    # still holds, and whether the process was told to resume.
    if content == []:
        lifecycle("started")
        answer = (f"continued at {resume_at} markers {markers_before(resume_at)}"
                  f" resume {os.environ.get('CLAUDE_CODE_RESUME_INTERRUPTED_TURN')}")
        send({"type": "assistant", "session_id": session, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}r", "role": "assistant", "content": [{"type": "text", "text": answer}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": answer, "session_id": session})
        lifecycle("completed")
        continue
    record("user", text, msg.get("uuid"))
    # What the fake does is the user's message, not the history handed over before it,
    # nor the note about background work that ended with an earlier process.
    full, text = text, text.rsplit("</conversation_history>\n\n", 1)[-1]
    text = text.rsplit("</server_restart>\n\n", 1)[-1]
    if "start a server: " in text or "listen on port " in text:
        sys.dont_write_bytecode = True  # its own module leaves no __pycache__ in the tree
        import fake_servers  # only here: a sandboxed test has this file alone
        fake_servers.run(text)
    # Claude runs a command only from the last block of a message in blocks: a command
    # in an earlier block, or ahead of an image, is words. The fake's other triggers
    # read the whole message.
    command = text
    if isinstance(content, list) and content:
        last = content[-1]
        command = last.get("text", "") if isinstance(last, dict) and last.get("type") == "text" else ""
    # FAKE_CLAUDE_REJECT_RESUME_FILE: once that file exists the provider refuses the server's
    # automatic resume with a 429 naming no reset.
    if os.path.exists(os.environ.get("FAKE_CLAUDE_REJECT_RESUME_FILE", "")) and text == "Continue where you left off.":
        send({"type": "result", "subtype": "success", "is_error": True, "api_error_status": 429, "result": "Rate limited", "session_id": session})
        continue
    # "draft then ask" with the draft on the lines after it: as Claude 5.1+ does, the text
    # it writes before its tool calls arrives only as a summary, so it sends the draft
    # whole with HAL-C2's send_to_user, then asks about it (Upstream #36384).
    if text.startswith("draft then ask\n"):
        draft = text.split("\n", 1)[1]
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}d", "role": "assistant", "content": [
            {"type": "thinking", "thinking": "Drafted the announcement."},
            {"type": "tool_use", "id": f"send-{turn}", "name": "mcp__hal-c2__send_to_user", "input": {"message": draft}}]}})
        send({"type": "user", "session_id": session, "message": {"role": "user", "content": [
            {"type": "tool_result", "tool_use_id": f"send-{turn}", "content": [{"type": "text", "text": json.dumps({"message": "Shown to the user. Don't repeat it."})}]}]}})
        send({"type": "control_request", "request_id": "perm-1", "request": {"subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": {"questions": [
            {"question": "Should I post the draft above?", "header": "Draft", "multiSelect": False,
             "options": [{"label": "Post it", "description": ""}, {"label": "Revise it", "description": ""}]}]}}})
        continue
    # "think, then ask: TEXT": Claude thinks, writes TEXT for the user and asks a question.
    # 5.1 and later send TEXT as a thinking block, earlier models as text (Upstream #18364).
    if text.startswith("think, then ask: "):
        said = text.removeprefix("think, then ask: ")
        late = re.match(r"claude-[a-z]+-5-[1-9](?!\d)", running)
        ask = {"questions": [{"question": "Which file?", "header": "File", "multiSelect": False,
                              "options": [{"label": "a.txt", "description": ""}, {"label": "b.txt", "description": ""}]}]}
        for block in [{"type": "thinking", "thinking": "Two files match."},
                      {"type": "thinking", "thinking": said} if late else {"type": "text", "text": said},
                      {"type": "tool_use", "id": f"ask-{turn}", "name": "AskUserQuestion", "input": ask}]:
            send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}t", "model": running.split("[")[0], "role": "assistant", "content": [block]}})
        send({"type": "control_request", "request_id": "perm-1", "request": {"subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": ask}})
        continue
    # A mod's terminal pane (Upstream #24320): the call it gates waits on input only Claude
    # Code's own terminal takes, so nothing more comes.
    if text.startswith("mod pane"):
        gated = text.removeprefix("mod pane run: ") if text.startswith("mod pane run: ") else None
        if gated:
            lifecycle("started")
            send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}p", "role": "assistant", "content": [
                {"type": "tool_use", "id": f"gated-{turn}", "name": "Bash", "input": {"command": gated}}]}})
        send({"type": "system", "subtype": "ui_panes", "session_id": session, "uuid": str(uuid.uuid4()),
              "panes": [{"id": "pane-1", "title": "Blast Radius", "plugin": "blast-radius", "rows": 10}],
              "shown_id": "pane-1", "focus_requested_id": "pane-1" if gated else None})
        if gated:
            send({"type": "system", "subtype": "ui_invalidate", "event": "ui.render", "session_id": session, "uuid": str(uuid.uuid4())})
            continue
    # "/rename X": Claude titles the session itself and says so, then answers the command.
    # "/rename" alone is refused.
    if command == "/rename" or command.startswith("/rename "):
        title = command.removeprefix("/rename").strip()
        refused = title == ""
        lifecycle("started")
        if not refused:
            session_title = title
            send({"type": "system", "subtype": "session_title_changed", "title": title, "session_id": session, "uuid": f"title-{turn}"})
        send({"type": "result", "subtype": "success", "is_error": refused, "num_turns": 0, "local_command": "rename", "session_id": session,
              "result": "Could not rename the session" if refused else f"Session renamed to: {title}",
              **({"user_message_uuids": [msg["uuid"]]} if msg.get("uuid") else {})})
        lifecycle("completed")
        continue
    # "schedule a wakeup in N minutes": Claude asks to be woken then, and ends its turn.
    # The test plays the turn the wakeup starts.
    if text.startswith("schedule a wakeup in "):
        minutes = int(text.split()[4])
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}w", "role": "assistant", "content": [
            {"type": "tool_use", "id": f"wakeup-{turn}", "name": "ScheduleWakeup",
             "input": {"delaySeconds": minutes * 60, "prompt": "check the build", "reason": "the build"}}]}})
        send({"type": "user", "session_id": session, "tool_use_result": {"scheduledFor": int(time.time() * 1000) + minutes * 60000, "clampedDelaySeconds": minutes * 60, "wasClamped": False},
              "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": f"wakeup-{turn}", "content": "Scheduled."}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "I will look again", "session_id": session})
        continue
    # "/compact": Claude summarises the conversation (compact_boundary) and answers with
    # a result that echoes the message's uuid, as Claude Code 2.1.285 does.
    # With FAKE_CLAUDE_HOLD_COMPACT it starts compacting and stays at it: the test plays
    # the rest.
    if command == "/compact" and os.environ.get("FAKE_CLAUDE_HOLD_COMPACT"):
        lifecycle("started")
        send({"type": "system", "subtype": "status", "status": "compacting", "session_id": session, "uuid": f"compacting-{turn}"})
        continue
    # FAKE_CLAUDE_COMPACT_FILE: while that file is there its text says what becomes of a
    # "/compact": "hold" stays at it, "fail" gives it up on its own.
    how = os.environ.get("FAKE_CLAUDE_COMPACT_FILE")
    how = open(how).read().strip() if how and os.path.exists(how) else ""
    if command == "/compact" and how in ("hold", "fail"):
        lifecycle("started")
        send({"type": "system", "subtype": "status", "status": "compacting", "session_id": session, "uuid": f"compacting-{turn}"})
        if how == "fail":
            send({"type": "system", "subtype": "status", "status": None, "compact_result": "failed", "compact_error": "Prompt is too long", "session_id": session})
            send({"type": "result", "subtype": "success", "is_error": False, "num_turns": 0, "result": "", "local_command": "compact", "session_id": session,
                  **({"user_message_uuids": [msg["uuid"]]} if msg.get("uuid") else {})})
            lifecycle("completed")
        continue
    if command == "/compact":
        lifecycle("started")
        send({"type": "system", "subtype": "compact_boundary", "session_id": session, "uuid": f"compact-{turn}",
              "compact_metadata": {"trigger": "manual", "pre_tokens": 27445, "post_tokens": 1192}})
        send({"type": "user", "session_id": session, "message": {"role": "user", "content": "<local-command-stdout>Compacted </local-command-stdout>"}})
        send({"type": "result", "subtype": "success", "is_error": False, "num_turns": 0, "result": "", "session_id": session,
              **({"user_message_uuids": [msg["uuid"]]} if msg.get("uuid") else {})})
        lifecycle("completed")
        continue
    # "/clear": Claude goes on in a new session, which it announces in a new init, with a
    # transcript of its own (FAKE_SESSIONS) that holds nothing of the cleared one.
    if command == "/clear":
        lifecycle("started")
        session, earlier, last_uuid = str(uuid.uuid4()), [], None
        if SESSIONS:
            transcript = os.path.join(folder, session + ".jsonl")
            open(transcript, "w").close()
        send({"type": "system", "subtype": "init", "session_id": session, "claude_code_version": VERSION, "model": running, "permissionMode": mode})
        send({"type": "result", "subtype": "success", "is_error": False, "num_turns": 0, "result": "", "session_id": session,
              **({"user_message_uuids": [msg["uuid"]]} if msg.get("uuid") else {})})
        lifecycle("completed")
        continue
    # "compact, then wait": Claude starts compacting the conversation and stays at it.
    # Files may come with it, which the message says after the user's text.
    if re.sub(r"\s*\[Attached [^\]]*\]", "", text).endswith("compact, then wait"):
        lifecycle("started")
        compacting = True
        send({"type": "system", "subtype": "status", "status": "compacting", "session_id": session, "uuid": f"compacting-{turn}"})
        continue
    # "/goal OBJECTIVE": Claude Code's own goal command. It says "Goal set" in a synthetic
    # message, works on it, and its Stop hook finds it unmet once ("Stop hook feedback")
    # before the turn goes on; the turn stays open for the test to end. With "in the
    # background" in the objective Claude starts a background subagent (agent-N, task
    # task-agent-N) and ends the turn while it runs, deferring the check. "/goal" alone
    # says the goal's state, "/goal clear" clears it. Like Claude Code, it reads "/goal
    # pause" as a goal named "pause". A goal "with a delegated task" ends its turns through
    # the Stop hooks (asks_stop_hook).
    if command == "/goal" or command.startswith("/goal "):
        synthetic = lambda said: send({"type": "assistant", "session_id": session, "parent_tool_use_id": None, "uuid": f"goal-uuid-{turn}",
                                       "message": {"id": f"m{turn}goal", "model": "<synthetic>", "role": "assistant", "content": [{"type": "text", "text": said}]}})
        objective = command[len("/goal"):].strip()
        if objective in ("", "clear"):
            said = ("No goal set" if goal is None else (f"Goal cleared: {goal}" if objective else f"Goal active: {goal} (not yet evaluated)"))
            if objective:
                goal = None
            synthetic(said)
            send({"type": "result", "subtype": "success", "is_error": False, "num_turns": 0, "result": said, "session_id": session})
            continue
        goal = objective
        synthetic(f"Goal set: {goal}")
        if "in the background" in goal:
            agent = f"agent-{turn}"
            send({"type": "assistant", "session_id": session, "parent_tool_use_id": None, "message": {"id": f"m{turn}g", "role": "assistant", "content": [{"type": "tool_use", "id": agent, "name": "Agent", "input": {
                "description": "Survey the repo", "prompt": "List what is in the repo", "subagent_type": "general-purpose", "run_in_background": True}}]}})
            send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{agent}", "tool_use_id": agent,
                  "description": "Survey the repo", "task_type": "local_agent", "prompt": "List what is in the repo", "is_backgrounded": True})
            send({"type": "user", "session_id": session, "parent_tool_use_id": None, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": agent,
                  "content": [{"type": "text", "text": f"Async agent launched successfully.\nagentId: task-{agent}"}]}]}})
            send({"type": "assistant", "session_id": session, "parent_tool_use_id": None, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}i", "role": "assistant", "content": [{"type": "text", "text": "A helper is surveying the repo"}]}})
            send({"type": "result", "subtype": "success", "is_error": False, "result": "A helper is surveying the repo", "session_id": session})
            continue
        send({"type": "assistant", "session_id": session, "parent_tool_use_id": None, "uuid": f"uuid-{turn}a", "message": {"id": f"m{turn}a", "role": "assistant", "content": [{"type": "text", "text": "Working on it"}]}})
        if "with a delegated task" in goal:
            unmet = True
            threading.Thread(target=end_goal_turn, daemon=True).start()
            continue
        send({"type": "user", "session_id": session, "parent_tool_use_id": None, "isSynthetic": True, "message": {"role": "user", "content": [
            {"type": "text", "text": f"Stop hook feedback:\n[{goal}]: the tests still fail"}]}})
        send({"type": "assistant", "session_id": session, "parent_tool_use_id": None, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}b", "role": "assistant", "content": [{"type": "text", "text": "Fixing the last test"}]}})
        continue
    # "usage limit until EPOCH": the plan's five-hour window rejects the turn until then,
    # a delegated task's included (read after its worker preamble). "until unknown" names
    # no reset time.
    if text.split("\nTask:\n")[-1].startswith("usage limit until "):
        resets = text.rsplit(" ", 1)[1]
        limit = {"status": "rejected", "rateLimitType": "five_hour"}
        if resets != "unknown":
            limit["resetsAt"] = int(resets)
        send({"type": "rate_limit_event", "session_id": session, "rate_limit_info": limit})
        # Claude Code writes this answer itself, so the turn used nothing.
        zero = {"input_tokens": 0, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0, "output_tokens": 0}
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}l", "role": "assistant", "usage": zero, "content": [{"type": "text", "text": "You've hit your limit"}]}})
        send({"type": "result", "subtype": "success", "is_error": True, "result": "You've hit your limit", "session_id": session, "usage": zero})
        continue
    if "long session" in text and "--resume" in sys.argv and "resume_return" in dialogs:
        send({"type": "control_request", "request_id": f"dialog-{turn}", "request": {"subtype": "request_user_dialog", "dialog_kind": "resume_return",
              "payload": {"sessionAgeMinutes": 135, "estimatedTokens": 182400}}})
        continue
    # "loop N": Claude is stuck, N times over editing a.py and running the same failing
    # test, then ends the turn; "loop N and wait" stays open after them until a steer or
    # an interrupt, as a turn that goes on.
    looping = re.search(r"\bloop (\d+)", text.split("</conversation_history>")[-1])
    if looping:
        for i in range(int(looping.group(1))):
            edit, test = f"edit-{turn}-{i}", f"test-{turn}-{i}"
            send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}e{i}", "role": "assistant", "content": [{"type": "tool_use", "id": edit, "name": "Edit", "input": {
                "file_path": "a.py", "old_string": "x", "new_string": "y"}}]}})
            send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": edit, "content": "The file a.py has been updated.", "is_error": False}]}})
            send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}t{i}", "role": "assistant", "content": [{"type": "tool_use", "id": test, "name": "Bash", "input": {"command": "pytest -q test_a.py"}}]}})
            send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": test,
                  "content": "FAILED test_a.py::test_a - AssertionError: assert 1 == 2\n1 failed in 0.02s", "is_error": True}]}})
        if "and wait" in text:
            continue
        send({"type": "assistant", "session_id": session, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}l", "role": "assistant", "content": [{"type": "text", "text": "Still failing"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "Still failing", "session_id": session})
        continue
    # "repair the test command": Claude edits a.py, finds the bare `pytest`
    # missing, and runs the tests through `python -m pytest` instead: what a
    # plugin's micro-skills learn an environment fact from.
    if "repair the test command" in text.split("</conversation_history>")[-1]:
        for call, name, given, said, failed in (
                ("edit", "Edit", {"file_path": "a.py", "old_string": "x", "new_string": "y"},
                 "The file a.py has been updated.", False),
                ("bare", "Bash", {"command": "pytest -q"},
                 "bash: pytest: command not found", True),
                ("fixed", "Bash", {"command": "python -m pytest -q"}, "4 passed in 0.01s", False)):
            tool_id = f"repair-{turn}-{call}"
            send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}r{call}", "role": "assistant", "content": [{"type": "tool_use", "id": tool_id, "name": name, "input": given}]}})
            send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tool_id,
                  "content": said, "is_error": failed}]}})
        send({"type": "assistant", "session_id": session, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}rd", "role": "assistant", "content": [{"type": "text", "text": "The tests pass"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "The tests pass", "session_id": session})
        continue
    # "have a subagent capture a page": an MCP tool returns a subagent text and an image.
    if "have a subagent capture a page" in text.split("</conversation_history>")[-1]:
        agent = f"agent-{turn}"
        capture = f"capture-{turn}"
        returned = lambda tool_id, content: {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tool_id, "is_error": False, "content": content}]}
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}s", "role": "assistant", "content": [{"type": "tool_use", "id": agent, "name": "Agent", "input": {
              "description": "Capture the page", "prompt": "Capture the page", "subagent_type": "general-purpose"}}]}})
        send({"type": "assistant", "session_id": session, "parent_tool_use_id": agent, "message": {"id": f"s{turn}", "role": "assistant", "content": [{"type": "tool_use", "id": capture, "name": "mcp__browser__capture", "input": {}}]}})
        send({"type": "user", "session_id": session, "parent_tool_use_id": agent, "message": returned(capture, [
              {"type": "text", "text": "The page."},
              {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": fake_codex_images.PNG_DATA}}])})
        send({"type": "user", "session_id": session, "message": returned(agent, [{"type": "text", "text": "Took a screenshot"}])})
        send({"type": "assistant", "session_id": session, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}sd", "role": "assistant", "content": [{"type": "text", "text": "Took a screenshot"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "Took a screenshot", "session_id": session})
        continue
    # "use a tool with an image": an MCP tool returns text and an image, as base64 data.
    if "use a tool with an image" in text.split("</conversation_history>")[-1]:
        tool_id = f"image-{turn}"
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}i", "role": "assistant", "content": [{"type": "tool_use", "id": tool_id, "name": "mcp__browser__capture", "input": {}}]}})
        send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tool_id, "is_error": False, "content": [
              {"type": "text", "text": "The page."},
              {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": fake_codex_images.PNG_DATA}}]}]}})
        send({"type": "assistant", "session_id": session, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}id", "role": "assistant", "content": [{"type": "text", "text": "Took a screenshot"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "Took a screenshot", "session_id": session})
        continue
    # "run the tests the working way": Claude runs the tests through
    # `python -m pytest` only, as one told the bare `pytest` is missing would.
    if "run the tests the working way" in text.split("</conversation_history>")[-1]:
        tool_id = f"working-{turn}"
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}w", "role": "assistant", "content": [{"type": "tool_use", "id": tool_id, "name": "Bash", "input": {"command": "python -m pytest -q"}}]}})
        send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tool_id,
              "content": "4 passed in 0.01s", "is_error": False}]}})
        send({"type": "assistant", "session_id": session, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}wd", "role": "assistant", "content": [{"type": "text", "text": "The tests pass"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "The tests pass", "session_id": session})
        continue
    # "answer halfway": Claude writes part of its answer (message half-uuid-N) and stays open,
    # as a turn the user stops mid-answer. Claude says it started the prompt first.
    if "answer halfway" in text.split("</conversation_history>")[-1]:
        lifecycle("started")
        send({"type": "assistant", "session_id": session, "uuid": f"half-uuid-{turn}", "message": {"id": f"m{turn}h", "role": "assistant", "content": [{"type": "text", "text": "Half an answer"}]}})
        continue
    # "stream halfway": the answer's text has started streaming and stays open. A steer that
    # cuts it off has Claude report the text it was at as a complete message first, unless
    # the prompt says "unreported".
    if "stream halfway" in text.split("</conversation_history>")[-1]:
        lifecycle("started")
        for event in ({"type": "message_start", "message": {"id": f"m{turn}h"}},
                      {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
                      {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Half an answer\n\nand the"}}):
            send({"type": "stream_event", "session_id": session, "event": event})
        if "unreported" not in text:
            streaming = {"type": "assistant", "session_id": session, "message": {"id": f"m{turn}h", "role": "assistant", "content": [{"type": "text", "text": "Half an answer\n\nand the"}]}}
        continue
    # "answer, then go on": Claude writes a whole answer, says why it stopped, and stays at
    # the turn, as when a hook holds it.
    if "answer, then go on" in text.split("</conversation_history>")[-1]:
        lifecycle("started")
        send({"type": "assistant", "session_id": session, "uuid": f"whole-uuid-{turn}", "message": {"id": f"m{turn}h", "role": "assistant", "content": [{"type": "text", "text": "A whole answer"}]}})
        send({"type": "stream_event", "session_id": session, "event": {"type": "message_delta", "delta": {"stop_reason": "end_turn"}}})
        continue
    # "stop halfway yourself": Claude writes part of its answer, then reports that the turn
    # was aborted, which no one asked of it.
    if "stop halfway yourself" in text.split("</conversation_history>")[-1]:
        lifecycle("started")
        send({"type": "assistant", "session_id": session, "uuid": f"half-uuid-{turn}", "message": {"id": f"m{turn}h", "role": "assistant", "content": [{"type": "text", "text": "Half an answer"}]}})
        send({"type": "result", "subtype": "error_during_execution", "is_error": True, "terminal_reason": "aborted_streaming", "session_id": session})
        continue
    # "hold the turn": Claude starts the turn and answers once the test lets it end (the
    # gate file "turn-released" in FAKE_CLAUDE_GATE), so messages can queue behind it.
    if text.split("</conversation_history>")[-1].strip() == "hold the turn":
        lifecycle("started")
        gate = os.path.join(os.environ["FAKE_CLAUDE_GATE"], "turn-released")
        for _ in range(3000):  # bounded: 30 s at most
            if os.path.exists(gate):
                break
            time.sleep(0.01)
        send({"type": "assistant", "session_id": session, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}r", "role": "assistant", "content": [{"type": "text", "text": "Released"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "Released", "session_id": session})
        continue
    # "run a foreground command": Claude starts the prompt and runs `npm run build`
    # (foreground-N) in the foreground, which runs on until the turn is stopped.
    if "run a foreground command" in text.split("</conversation_history>")[-1]:
        lifecycle("started")
        foreground = f"foreground-{turn}"
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}f", "role": "assistant", "content": [
            {"type": "tool_use", "id": foreground, "name": "Bash", "input": {"command": "npm run build"}}]}})
        continue
    # "leave a tool pending": Claude calls Bash (tool-pending-N) and the call runs on, so
    # the turn stays open with a tool call pending.
    # "wait in a long tool call" is one Claude had started, which a steer interrupts
    # (Upstream #34183).
    # "finish as the model changes": the turn runs on until the host changes the model.
    if "finish as the model changes" in text:
        finish_on_model = True
        continue
    if "leave a tool pending" in text or "wait in a long tool call" in text:
        pending_tool = f"tool-pending-{turn}"
        pending_kind = "interrupted" if "wait in a long tool call" in text else "cancelled"
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}p", "role": "assistant", "content": [
            {"type": "tool_use", "id": pending_tool, "name": "Bash", "input": {"command": "npm test"}}]}})
        continue
    # A handoff's earlier conversation is history, not a directive, and so is a
    # delegated task's worker preamble (it asks the worker to finish its own waiting).
    if "wait" in text.split("</conversation_history>")[-1].split("\nTask:\n")[-1]:
        # "start and wait": Claude says it started the prompt, and says nothing more.
        if "start and wait" in text and msg.get("uuid"):
            send({"type": "command_lifecycle", "session_id": session, "command_uuid": msg["uuid"], "state": "started"})
        if "HAL-C2 waits for" in text:
            sys.dont_write_bytecode = True  # its own module leaves no __pycache__ in the tree
            import fake_hal_c2_call
            fake_hal_c2_call.begin(text, mcp_servers["hal-c2"]["url"], mcp_servers["hal-c2"]["headers"]["Authorization"])
        continue
    # "start a turn, then fail": Claude starts the prompt, and its result is an error that
    # reports the turn's usage. Read at the message's end, as history may come before it.
    if text.endswith("start a turn, then fail"):
        lifecycle("started")
        send({"type": "result", "subtype": "error_during_execution", "is_error": True, "session_id": session,
              "usage": {"input_tokens": 1000, "output_tokens": 50}})
        continue
    # "never start a turn": Claude finishes the prompt without running a turn for it, as
    # it does one whose uuid its transcript already holds; "never start a turn (STATE)"
    # ends it in another lifecycle state (discarded, refused); "never start a turn, mid-answer"
    # has begun an answer of its own (message_start, with no block yet) when it ends it.
    if "never start a turn" in text:
        if "never start a turn, mid-answer" in text.split("</conversation_history>")[-1]:
            send({"type": "stream_event", "session_id": session, "event": {"type": "message_start", "message": {"id": f"m{turn}s"}}})
        ended = re.search(r"never start a turn \((\w+)\)", text)
        send({"type": "command_lifecycle", "session_id": session, "command_uuid": msg.get("uuid"), "state": ended.group(1) if ended else "completed"})
        continue
    # "grow the conversation": with an autoCompactWindow in --settings the conversation
    # outgrows it and Claude compacts (compact_boundary) before it answers.
    if "grow the conversation" in text:
        window = json.loads(sys.argv[sys.argv.index("--settings") + 1]).get("autoCompactWindow") if "--settings" in sys.argv else None
        if window:
            send({"type": "system", "subtype": "compact_boundary", "session_id": session, "uuid": f"compact-{turn}",
                  "compact_metadata": {"trigger": "auto", "pre_tokens": window + 5000, "post_tokens": 42000}})
        send({"type": "assistant", "session_id": session, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}k", "role": "assistant", "content": [{"type": "text", "text": "It grew"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "It grew", "session_id": session})
        continue
    # "create tasks: A, B": Claude's task tools create one task per subject, numbered on
    # from those the session keeps in $CLAUDE_CONFIG_DIR/tasks/<session id>/, each saved
    # there before Claude reports it, and the turn ends.
    if text.startswith("create tasks: "):
        folder = os.path.join(os.environ["CLAUDE_CONFIG_DIR"], "tasks", session)
        os.makedirs(folder, exist_ok=True)
        kept = [int(name[:-5]) for name in os.listdir(folder) if re.fullmatch(r"\d+\.json", name)]
        for number, subject in enumerate(text[len("create tasks: "):].split(", "), max(kept, default=0) + 1):
            task_id, call = str(number), f"task-create-{turn}-{number}"
            with open(os.path.join(folder, f"{task_id}.json"), "w") as f:
                json.dump({"id": task_id, "subject": subject, "description": "", "status": "pending"}, f)
            send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}c{number}", "role": "assistant", "content": [
                {"type": "tool_use", "id": call, "name": "TaskCreate", "input": {"subject": subject}}]}})
            send({"type": "user", "session_id": session, "message": {"role": "user", "content": [
                {"type": "tool_result", "tool_use_id": call, "content": "Task tool finished.", "is_error": False}]},
                  "tool_use_result": {"task": {"id": task_id, "subject": subject}}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "Tasks created", "session_id": session})
        continue
    # "start a monitor": the Monitor tool watches a command (task task-mon-N) and the
    # turn ends while it runs. "start a monitor and hold the turn" holds the turn's
    # answer until the test has marked the monitor as awaited (the gate file
    # "monitor-awaited" in FAKE_CLAUDE_GATE), as `hal_c2_background_wait` does in a turn.
    if "start a monitor" in text:
        mon = f"mon-{turn}"
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}g", "role": "assistant", "content": [{"type": "tool_use", "id": mon, "name": "Monitor", "input": {
            "command": "tail -f log/dev.log", "description": "Watch the dev log", "persistent": False}}]}})
        send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{mon}", "tool_use_id": mon,
              "description": "Watch the dev log", "task_type": "monitor"})
        send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": mon,
              "content": f"Monitor started (task task-{mon})", "is_error": False}]}})
        if "and hold the turn" in text:
            gate = os.path.join(os.environ["FAKE_CLAUDE_GATE"], "monitor-awaited")
            for _ in range(3000):  # bounded: 30 s at most
                if os.path.exists(gate):
                    break
                time.sleep(0.01)
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}i", "role": "assistant", "content": [{"type": "text", "text": "Watching the log"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "Watching the log", "session_id": session})
        continue
    # "subagent has the last word": Claude starts a background subagent (agent-N) and
    # answers, and the subagent's message (sub-uuid-N) comes after Claude's (uuid-N)
    # before the turn ends.
    if text == "subagent has the last word":
        agent = f"agent-{turn}"
        send({"type": "assistant", "session_id": session, "parent_tool_use_id": None, "uuid": f"uuid-{turn}s", "message": {"id": f"m{turn}s", "role": "assistant", "content": [{"type": "tool_use", "id": agent, "name": "Agent", "input": {
            "description": "Helper", "prompt": "look around", "subagent_type": "general-purpose", "run_in_background": True}}]}})
        send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{agent}", "tool_use_id": agent,
              "description": "Helper", "task_type": "local_agent", "prompt": "look around", "is_backgrounded": True})
        send({"type": "user", "session_id": session, "parent_tool_use_id": None, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": agent,
              "content": [{"type": "text", "text": "Async agent launched"}]}]}})
        send({"type": "assistant", "session_id": session, "parent_tool_use_id": None, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}u", "role": "assistant", "content": [{"type": "text", "text": "A helper is looking around"}]}})
        send({"type": "assistant", "session_id": session, "parent_tool_use_id": agent, "uuid": f"sub-uuid-{turn}", "message": {"id": f"s{turn}", "role": "assistant", "content": [{"type": "text", "text": "Looking around"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    # "subagent works on: TASK": a subagent (tool use agent-N) runs TASK in the turn,
    # its own messages under its tool call: partial text, then text, a Bash call and a
    # task list, their results, and its answer "The tests pass". A TASK "... using NAME"
    # has it call the tool NAME in place of the task list.
    if text.startswith("subagent works on: "):
        agent, task = f"agent-{turn}", text[len("subagent works on: "):]
        listing = task.split(" using ", 1)[1] if " using " in task else "TodoWrite"
        side = lambda msg: send({**msg, "session_id": session, "parent_tool_use_id": agent})
        send({"type": "assistant", "session_id": session, "parent_tool_use_id": None, "message": {"id": f"m{turn}s", "role": "assistant", "content": [{"type": "tool_use", "id": agent, "name": "Agent", "input": {
            "description": "Helper", "prompt": task, "subagent_type": "general-purpose"}}]}})
        send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{agent}", "tool_use_id": agent,
              "description": "Helper", "task_type": "local_agent", "prompt": task, "is_backgrounded": False})
        side({"type": "user", "message": {"role": "user", "content": task}})
        side({"type": "stream_event", "event": {"type": "message_start", "message": {"id": f"s{turn}a"}}})
        side({"type": "stream_event", "event": {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}})
        side({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Running the"}}})
        side({"type": "assistant", "uuid": f"sub-uuid-{turn}a", "message": {"id": f"s{turn}a", "role": "assistant", "content": [
            {"type": "text", "text": "Running the tests"},
            {"type": "tool_use", "id": f"sub-bash-{turn}", "name": "Bash", "input": {"command": "mix test"}},
            {"type": "tool_use", "id": f"sub-todo-{turn}", "name": listing, "input": {"todos": [{"content": "Run the tests", "status": "in_progress", "activeForm": "Running"}]}}]}})
        side({"type": "user", "message": {"role": "user", "content": [
            {"type": "tool_result", "tool_use_id": f"sub-bash-{turn}", "content": "12 tests, 0 failures", "is_error": False},
            {"type": "tool_result", "tool_use_id": f"sub-todo-{turn}", "content": "Todos updated", "is_error": False}]}})
        side({"type": "assistant", "uuid": f"sub-uuid-{turn}b", "message": {"id": f"s{turn}b", "role": "assistant", "content": [{"type": "text", "text": "The tests pass"}]}})
        send({"type": "user", "session_id": session, "parent_tool_use_id": None, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": agent,
              "content": [{"type": "text", "text": "The tests pass"}]}]}})
        send({"type": "assistant", "session_id": session, "parent_tool_use_id": None, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}u", "role": "assistant", "content": [{"type": "text", "text": "The subagent says the tests pass"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    # "subagent and parent approve run: CMD": a subagent (agent-N) asks to run CMD while
    # the parent asks to run "git push" beside it; both wait on their own answer.
    if text.startswith("subagent and parent approve run: "):
        agent, cmd = f"agent-{turn}", text.split("run: ", 1)[1]
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}s", "role": "assistant", "content": [
            {"type": "tool_use", "id": agent, "name": "Agent", "input": {"description": "Helper", "prompt": f"run {cmd}", "subagent_type": "general-purpose"}},
            {"type": "tool_use", "id": f"parent-bash-{turn}", "name": "Bash", "input": {"command": "git push"}}]}})
        send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{agent}", "tool_use_id": agent,
              "description": "Helper", "task_type": "local_agent", "prompt": f"run {cmd}", "is_backgrounded": False})
        send({"type": "assistant", "session_id": session, "parent_tool_use_id": agent, "message": {"id": f"m{turn}t", "role": "assistant", "content": [
            {"type": "tool_use", "id": f"{agent}-bash-{turn}", "name": "Bash", "input": {"command": cmd}}]}})
        both_asking = {f"perm-{agent}": (agent, cmd), "perm-parent": (None, "git push")}
        send({"type": "control_request", "request_id": f"perm-{agent}", "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": cmd},
              "tool_use_id": f"{agent}-bash-{turn}", "agent_id": f"sub-{agent}"}})
        send({"type": "control_request", "request_id": "perm-parent", "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "git push"},
              "tool_use_id": f"parent-bash-{turn}"}})
        continue
    if text.startswith("subagent "):
        agent, bash = f"agent-{turn}", f"bash-{turn}"
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}s", "role": "assistant", "content": [{"type": "tool_use", "id": agent, "name": "Agent", "input": {
            "description": "Helper", "prompt": text[len("subagent "):], "subagent_type": "general-purpose"}}]}})
        send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{agent}", "tool_use_id": agent,
              "description": "Helper", "task_type": "local_agent", "prompt": text[len("subagent "):], "is_backgrounded": False})
        if "approve run: " in text:
            cmd = text.split("run: ", 1)[1]
            asking_subagent = (agent, cmd)
            send({"type": "control_request", "request_id": f"perm-{agent}", "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": cmd},
                  "permission_suggestions": [{"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": cmd}], "behavior": "allow", "destination": "localSettings"}]}})
            continue
        send({"type": "assistant", "session_id": session, "parent_tool_use_id": agent, "message": {"id": f"m{turn}t", "role": "assistant", "content": [{"type": "tool_use", "id": bash, "name": "Bash", "input": {
            "command": "npm run dev", "description": "Dev server", "run_in_background": True}}]}})
        send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{bash}", "tool_use_id": bash,
              "description": "Dev server", "task_type": "local_bash"})
        send({"type": "user", "session_id": session, "parent_tool_use_id": agent, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": bash,
              "content": f"Command running in background with ID: task-{bash}", "is_error": False}]}})
        send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": agent,
              "content": [{"type": "text", "text": "Dev server started"}]}]}})
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}u", "role": "assistant", "content": [{"type": "text", "text": "The subagent started the dev server"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    # "five subagents approve run: CMD": five subagents (agent-N-1..5) each ask to run CMD
    # and wait on their own answer.
    if text.startswith("five subagents approve run: "):
        cmd = text.split("run: ", 1)[1]
        agents = [f"agent-{turn}-{n}" for n in range(1, 6)]
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}s", "role": "assistant", "content": [
            {"type": "tool_use", "id": agent, "name": "Agent", "input": {"description": f"Helper {n}", "prompt": f"run {cmd}", "subagent_type": "general-purpose"}}
            for n, agent in enumerate(agents, 1)]}})
        for n, agent in enumerate(agents, 1):
            send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{agent}", "tool_use_id": agent,
                  "description": f"Helper {n}", "task_type": "local_agent", "prompt": f"run {cmd}", "is_backgrounded": False})
            five_asking[f"perm-{agent}"] = (agent, cmd)
            send({"type": "control_request", "request_id": f"perm-{agent}", "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": cmd},
                  "tool_use_id": f"{agent}-bash", "agent_id": f"sub-{agent}"}})
        continue
    # "background commands: A, B": one background Bash per name (tool use NAME-N, task
    # task-NAME-N, spaces as dashes, described by its name), the turn ending while they run.
    if text.startswith("background commands: "):
        names = [n.strip() for n in text[len("background commands: "):].split(",") if n.strip()]
        for name in names:
            tool = f"{name.replace(' ', '-')}-{turn}"
            send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}{tool}", "role": "assistant", "content": [{"type": "tool_use", "id": tool, "name": "Bash", "input": {
                "command": f"run {name}", "description": name, "run_in_background": True}}]}})
            send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{tool}", "tool_use_id": tool,
                  "description": name, "task_type": "local_bash"})
            send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tool,
                  "content": f"Command running in background with ID: task-{tool}", "is_error": False}]}})
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}i", "role": "assistant", "content": [{"type": "text", "text": "They are running"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "They are running", "session_id": session})
        continue
    # "print as it goes": a foreground Bash command (print-N, task task-print-N) that printed
    # "Compiling\n" to its output file and still runs, holding the turn; "print in the
    # background" runs it in the background and ends the turn. The file is where Claude Code
    # keeps it, and its path is appended to the file FAKE_CLAUDE_OUTPUTS names.
    if text in ("print as it goes", "print in the background"):
        tool, background = f"print-{turn}", text == "print in the background"
        temp = os.environ.get("CLAUDE_CODE_TMPDIR") or ("/tmp" if sys.platform == "darwin" else
            os.environ.get("TMPDIR") or os.environ.get("TMP") or os.environ.get("TEMP") or "/tmp")
        tasks = os.path.join(temp, f"claude-{os.getuid()}", re.sub(r"[^A-Za-z0-9]", "-", os.getcwd())[-80:], session, "tasks")
        os.makedirs(tasks, exist_ok=True)
        with open(os.path.join(tasks, f"task-{tool}.output"), "w") as f:
            f.write("Compiling\n")
        with open(os.environ["FAKE_CLAUDE_OUTPUTS"], "a") as f:
            f.write(os.path.join(tasks, f"task-{tool}.output") + "\n")
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}{tool}", "role": "assistant", "content": [{"type": "tool_use", "id": tool, "name": "Bash", "input": {
            "command": "make", "description": "Build", **({"run_in_background": True} if background else {})}}]}})
        send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{tool}", "tool_use_id": tool,
              "description": "Build", "task_type": "local_bash", "is_backgrounded": background})
        if background:
            send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tool,
                  "content": f"Command running in background with ID: task-{tool}", "is_error": False}]}})
            send({"type": "result", "subtype": "success", "is_error": False, "result": "It is running", "session_id": session})
        continue
    # "leave a job in its own group": a background command that moved to a process group of
    # its own, as a shell with job control moves one; the answer is its pid.
    if text == "leave a job in its own group":
        import subprocess
        job = subprocess.Popen(["sleep", "600"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}j", "role": "assistant", "content": [{"type": "text", "text": f"job {job.pid}"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": f"job {job.pid}", "session_id": session})
        continue
    # "run a foreground survey": a subagent (agent-N) the turn waits on, until it is moved
    # to the background or a steer cuts it off ("background_tasks" above).
    if text == "run a foreground survey":
        foreground_agent = f"agent-{turn}"
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}g", "role": "assistant", "content": [{"type": "tool_use", "id": foreground_agent, "name": "Agent", "input": {
            "description": "Survey the repo", "prompt": "List what is in the repo", "subagent_type": "general-purpose"}}]}})
        send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{foreground_agent}", "tool_use_id": foreground_agent,
              "description": "Survey the repo", "task_type": "local_agent", "prompt": "List what is in the repo", "is_backgrounded": False})
        continue
    # "start a self-resuming survey": a background subagent (agent-N, task task-agent-N)
    # whose turn ends while a command of its own runs on. After the turn Claude reports
    # the subagent completed ("Waiting on the build") and wakes the parent, which answers.
    # Once the test opens the gate file "subagent-resumes" in FAKE_CLAUDE_GATE, Claude
    # resumes the subagent under its original task and launch call while the parent is
    # idle: it starts again, calls Bash (sub-bash-N) and reports progress. Once the gate
    # "subagent-done" opens, the subagent answers and Claude reports it completed again
    # and wakes the parent (Upstream #23831).
    if text == "start a self-resuming survey":
        agent = f"agent-{turn}"
        started = {"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{agent}", "tool_use_id": agent,
                   "description": "Survey the repo", "task_type": "local_agent", "prompt": "List what is in the repo", "is_backgrounded": True}
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}g", "role": "assistant", "content": [{"type": "tool_use", "id": agent, "name": "Agent", "input": {
            "description": "Survey the repo", "prompt": "List what is in the repo", "subagent_type": "general-purpose", "run_in_background": True}}]}})
        send(started)
        send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": agent,
              "content": [{"type": "text", "text": f"Async agent launched successfully.\nagentId: task-{agent}"}]}]}})
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}i", "role": "assistant", "content": [{"type": "text", "text": "The survey is running"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "The survey is running", "session_id": session})

        def self_resume(agent=agent, started=started, n=turn):
            def wake(n, text):
                send({"type": "system", "subtype": "init", "session_id": session, "claude_code_version": VERSION, "model": running, "permissionMode": mode})
                send({"type": "assistant", "session_id": session, "message": {"id": f"m-wake-{n}", "role": "assistant", "content": [{"type": "text", "text": text}]}})
                send({"type": "result", "subtype": "success", "is_error": False, "num_turns": 1, "result": text,
                      "origin": {"kind": "task-notification"}, "session_id": session})

            def gate(name):
                path = os.path.join(os.environ["FAKE_CLAUDE_GATE"], name)
                for _ in range(3000):  # bounded: 30 s at most
                    if os.path.exists(path):
                        return True
                    time.sleep(0.01)
                return False

            sub = lambda m: send({**m, "session_id": session, "parent_tool_use_id": agent})
            send({"type": "system", "subtype": "task_notification", "session_id": session, "task_id": f"task-{agent}", "tool_use_id": agent,
                  "status": "completed", "summary": "Waiting on the build"})
            wake(f"{n}a", "Noted")
            if not gate("subagent-resumes"):
                return
            send(started)
            sub({"type": "assistant", "message": {"id": f"s{n}r", "role": "assistant", "content": [{"type": "tool_use", "id": f"sub-bash-{n}", "name": "Bash",
                 "input": {"command": "mix test"}}]}})
            send({"type": "system", "subtype": "task_progress", "session_id": session, "task_id": f"task-{agent}", "tool_use_id": agent,
                  "description": "Running the tests"})
            if not gate("subagent-done"):
                return
            sub({"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": f"sub-bash-{n}", "content": "12 tests, 0 failures"}]}})
            sub({"type": "assistant", "message": {"id": f"s{n}d", "role": "assistant", "content": [{"type": "text", "text": "The survey is done"}]}})
            send({"type": "system", "subtype": "task_notification", "session_id": session, "task_id": f"task-{agent}", "tool_use_id": agent,
                  "status": "completed", "summary": "The survey is done"})
            wake(f"{n}b", "The survey finished")

        threading.Thread(target=self_resume, daemon=True).start()
        continue
    # "in the background": a background subagent (agent-N) and command (bash-N); "only
    # the subagent" or "only the command" leaves the other out. "..., and hold the turn"
    # holds the turn's answer until the test lets it end (the gate file "turn-released"
    # in FAKE_CLAUDE_GATE), so messages can queue behind it.
    if "in the background" in text:
        agent, bash = f"agent-{process_ids}{turn}", f"bash-{process_ids}{turn}"
        if "only the command" not in text:
            send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}g", "role": "assistant", "content": [{"type": "tool_use", "id": agent, "name": "Agent", "input": {
                "description": "Survey the repo", "prompt": "List what is in the repo", "subagent_type": "general-purpose", "run_in_background": True}}]}})
            send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{agent}", "tool_use_id": agent,
                  "description": "Survey the repo", "task_type": "local_agent", "prompt": "List what is in the repo", "is_backgrounded": True})
            send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": agent,
                  "content": [{"type": "text", "text": f"Async agent launched successfully.\nagentId: task-{agent}"}]}]}})
        if "only the subagent" not in text:
            send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}h", "role": "assistant", "content": [{"type": "tool_use", "id": bash, "name": "Bash", "input": {
                "command": "npm run build", "description": "Build", "run_in_background": True}}]}})
            send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{bash}", "tool_use_id": bash,
                  "description": "Build", "task_type": "local_bash"})
            send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": bash,
                  "content": f"Command running in background with ID: task-{bash}", "is_error": False}]}})
        if "and hold the turn" in text:
            gate = os.path.join(os.environ["FAKE_CLAUDE_GATE"], "turn-released")
            for _ in range(3000):  # bounded: 30 s at most
                if os.path.exists(gate):
                    break
                time.sleep(0.01)
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}i", "role": "assistant", "content": [{"type": "text", "text": "Both are running"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "Both are running", "session_id": session})
        continue
    # "start a workflow": the turn ends with a workflow (workflow-N, task task-workflow-N)
    # running in the background.
    if text == "start a workflow":
        flow = f"workflow-{turn}"
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}g", "role": "assistant", "content": [{"type": "tool_use", "id": flow, "name": "Workflow", "input": {"name": "review-all"}}]}})
        send({"type": "system", "subtype": "task_started", "session_id": session, "task_id": f"task-{flow}", "tool_use_id": flow,
              "description": "Review every module", "task_type": "local_workflow", "workflow_name": "review-all", "is_backgrounded": True})
        send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": flow,
              "content": [{"type": "text", "text": f"Workflow launched in background. Task ID: task-{flow}"}]}]}})
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}i", "role": "assistant", "content": [{"type": "text", "text": "The workflow is running"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "The workflow is running", "session_id": session})
        continue
    # FAKE_CLAUDE_SIGNED_OUT: a CLI with no login answers every message with an auth error.
    if os.environ.get("FAKE_CLAUDE_SIGNED_OUT"):
        send({"type": "assistant", "session_id": session, "parent_tool_use_id": None, "error": "authentication_failed", "message": {"id": f"m{turn}x", "role": "assistant", "content": [{"type": "text", "text": "Invalid API key · Please run /login"}]}})
        send({"type": "result", "subtype": "success", "is_error": True, "result": "Invalid API key · Please run /login", "session_id": session})
        continue
    # MCP elicitations: a tool asking the user mid-turn. The answer's action is
    # what the tool is told ("elicitation ACTION"), and the turn ends on it.
    if text.startswith("mcp "):
        ask = text[len("mcp "):]
        base = {"type": "control_request", "request_id": "elicit-1", "request": {"subtype": "elicitation", "mcp_server_name": "demo"}}
        if ask.startswith("confirm"):
            pending_elicit = ("elicit-1", "twice" in ask)
            base["request"].update({"message": "Delete the file?", "mode": "form", "requested_schema": {"type": "object", "properties": {}}})
        elif ask == "sign in":
            pending_elicit = ("elicit-1", False)
            base["request"].update({"message": "Sign in to continue", "mode": "url", "url": "https://example.com/login", "elicitation_id": "login-1"})
        elif ask == "form":
            pending_elicit = ("elicit-1", False)
            base["request"].update({"message": "Name the file", "mode": "form", "requested_schema": {"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"]}})
        elif ask == "undescribed":
            pending_elicit = ("elicit-1", False)
            base["request"].update({"message": "The tool needs input", "mode": "form"})
        if pending_elicit:
            send(base)
            continue
    # "start plugin server COMMAND": COMMAND runs as a plugin's stdio MCP server until this
    # process ends, which stops the server and nothing the server started, as Claude Code does.
    # The turn answers once the server has printed a line.
    if text.startswith("start plugin server "):
        server = subprocess.Popen(text.split()[3:], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        server.stdout.readline()
        plugin_servers.append(server)
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    if text in ("which tools", "run env") or text.startswith("run git "):
        if text == "which tools":
            answer = "tools: " + (", ".join(sorted(mcp_servers)) or "none")
        else:
            command = text.split()[1:]
            answer = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True).stdout
        send({"type": "assistant", "session_id": session, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}t", "role": "assistant", "content": [{"type": "text", "text": answer}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    if "where are we" in text:
        send({"type": "assistant", "session_id": session, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}w", "role": "assistant", "content": [{"type": "text", "text": f"resumed at {resume_at} fork {'--fork-session' in sys.argv} history {'<conversation_history>' in full}" + (f" earlier [{' | '.join(earlier)}]" if SESSIONS else "")}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    # "edit a file": a Write tool call, and the file really is written.
    if text == "edit a file":
        send({"type": "assistant", "session_id": session, "uuid": f"uuid-{turn}", "message": {"id": f"m{turn}w", "role": "assistant", "content": [{"type": "tool_use", "id": f"write-{turn}", "name": "Write", "input": {"file_path": "edited.txt", "content": "edited by the turn\n"}}]}})
        with open("edited.txt", "w") as f:
            f.write("edited by the turn\n")
        send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": f"write-{turn}", "content": "File created", "is_error": False}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    # "call a skill": two Skill calls, one with arguments and one without.
    if text == "call a skill":
        for tool, extra in [(f"skill-args-{turn}", {"args": "with care"}), (f"skill-bare-{turn}", {})]:
            send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}{tool}", "role": "assistant", "content": [{"type": "tool_use", "id": tool, "name": "Skill", "input": {"skill": "demo", **extra}}]}})
            send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tool, "content": "skill ran", "is_error": False}]}})
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}u", "role": "assistant", "content": [{"type": "text", "text": "Ran the demo skill"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    if "approve" in text and mode == "auto":
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}u", "role": "assistant", "content": [{"type": "tool_use", "id": f"tool-{turn}", "name": "Bash", "input": {"command": "touch x"}}]}})
        send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": f"tool-{turn}", "content": "", "is_error": False}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    # "approve once": the safety check's ask, which a session rule does not skip.
    if text.startswith("approve once"):
        ask_once()
        continue
    # "approve rewrite": a delete whose check names a safer spelling, asked about once;
    # "approve stubborn" asks about the very same command a second time.
    if text.startswith("approve rewrite"):
        ask_rm("perm-rewrite")
        continue
    if text.startswith("approve stubborn"):
        ask_rm("perm-rm-first")
        continue
    # "approve future": an ask of a kind a newer Claude Code added, which HAL-C2 does
    # not know whether bypassing permissions would skip (#1536).
    if text.startswith("approve future"):
        send({"type": "control_request", "request_id": "perm-future", "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "touch y"},
              "decision_reason": "a check this MC has never heard of", "decision_reason_type": "futureCheck"}})
        continue
    if "approve" in text:
        cmd = text.split("run: ", 1)[1] if "run: " in text else "touch x"
        if cmd in session_rules or None in session_rules:
            send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}r", "role": "assistant", "content": [{"type": "text", "text": f"ran {cmd} without asking"}]}})
            send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
            continue
        # Claude Code's request ids are unique; a resumed process must not reuse the first's.
        perm = f"perm-{uuid.uuid4().hex[:8]}" if "--resume" in sys.argv else "perm-1"
        suggestions = [{"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": cmd}], "behavior": "allow", "destination": "localSettings"}]
        # "approve a mode too": it also suggests a broader mode for the session; "approve a
        # mode only", nothing else.
        if text.startswith("approve a mode"):
            suggestions = (suggestions if "too" in text else []) + [{"type": "setMode", "mode": "bypassPermissions", "destination": "session"}]
        send({"type": "control_request", "request_id": perm, "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": cmd},
              "permission_suggestions": suggestions}})
        continue
    # "question first" asks before it plans; the answer brings the plan.
    if "question first" in text:
        asked_before_plan = True
        send({"type": "control_request", "request_id": "perm-1", "request": {"subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": {"questions": [
            {"question": "Which color?", "header": "Color", "multiSelect": False,
             "options": [{"label": "Red", "description": "Warm"}, {"label": "Blue", "description": ""}]}]}}})
        continue
    # "enter plan mode yourself": Claude calls EnterPlanMode, which puts its session in
    # plan mode; "which mode" says the mode the session runs in.
    if "enter plan mode yourself" in text:
        mode = "plan"
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}p", "role": "assistant", "content": [{"type": "tool_use", "id": f"enter-plan-{turn}", "name": "EnterPlanMode", "input": {}}]}})
        send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": f"enter-plan-{turn}", "content": "Entered plan mode."}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "planning", "session_id": session})
        continue
    # "what model are you?" says the model the session runs now: launched on, or taken live.
    if "what model are you?" in text:
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}w", "role": "assistant", "content": [{"type": "text", "text": f"I am {running}"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": f"I am {running}", "session_id": session})
        continue
    if "which mode" in text:
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}m", "role": "assistant", "content": [{"type": "text", "text": f"mode {mode}"}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": f"mode {mode}", "session_id": session})
        continue
    if "plan" in text:
        send({"type": "control_request", "request_id": "perm-1", "request": {"subtype": "can_use_tool", "tool_name": "ExitPlanMode", "input": {"plan": "# Plan\n- do it"}}})
        continue
    if "todo twice" in text:
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}ta", "role": "assistant", "content": [{"type": "tool_use", "id": f"todo-a-{turn}", "name": "TodoWrite", "input": {"todos": [
            {"content": "Read the code", "status": "in_progress", "activeForm": "Reading"}, {"content": "Fix it", "status": "pending", "activeForm": "Fixing"}, {"content": "Ship it", "status": "pending", "activeForm": "Shipping"}]}}]}})
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}tb", "role": "assistant", "content": [{"type": "tool_use", "id": f"todo-b-{turn}", "name": "TodoWrite", "input": {"todos": [
            {"content": "Read the code", "status": "completed", "activeForm": "Reading"}, {"content": "Fix it", "status": "completed", "activeForm": "Fixing"}, {"content": "Ship it", "status": "in_progress", "activeForm": "Shipping"}]}}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    if "todo three" in text:
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}t", "role": "assistant", "content": [{"type": "tool_use", "id": f"todo-{turn}", "name": "TodoWrite", "input": {"todos": [
            {"content": "Read the code", "status": "completed", "activeForm": "Reading"}, {"content": "Fix it", "status": "in_progress", "activeForm": "Fixing"}, {"content": "Ship it", "status": "pending", "activeForm": "Shipping"}]}}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    if "todo done" in text:
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}t", "role": "assistant", "content": [{"type": "tool_use", "id": f"todo-{turn}", "name": "TodoWrite", "input": {"todos": [
            {"content": "Read the code", "status": "completed", "activeForm": "Reading"}, {"content": "Fix it", "status": "completed", "activeForm": "Fixing"}]}}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    if "todo" in text:
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}t", "role": "assistant", "content": [{"type": "tool_use", "id": f"todo-{turn}", "name": "TodoWrite", "input": {"todos": [
            {"content": "Read the code", "status": "completed", "activeForm": "Reading"}, {"content": "Fix it", "status": "in_progress", "activeForm": "Fixing"}]}}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    # "ask two": two questions, the second without a heading of its own.
    if text.startswith("ask two"):
        send({"type": "control_request", "request_id": "perm-1", "request": {"subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": {"questions": [
            {"question": "Which color?", "header": "Color", "multiSelect": False,
             "options": [{"label": "Red", "description": "Warm"}, {"label": "Blue", "description": ""}]},
            {"question": "How big?", "multiSelect": False,
             "options": [{"label": "Small", "description": ""}, {"label": "Large", "description": ""}]}]}}})
        continue
    # "ask skip": a choice whose description is blank (Upstream #21762).
    if text.startswith("ask skip"):
        send({"type": "control_request", "request_id": "perm-1", "request": {"subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": {"questions": [
            {"question": "What should we add?", "header": "Scope", "multiSelect": False,
             "options": [{"label": "Docs", "description": "Write the docs"}, {"label": "Skip", "description": "   "}]}]}}})
        continue
    # "ask preview": an option with a preview (Upstream #21932).
    if text.startswith("ask preview"):
        send({"type": "control_request", "request_id": "perm-1", "request": {"subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": {"questions": [
            {"question": "Which database?", "header": "Store", "multiSelect": False,
             "options": [{"label": "Postgres", "description": "Relational", "preview": "```sql\nCREATE TABLE orders (id serial);\n```"},
                         {"label": "SQLite", "description": "Embedded"}]}]}}})
        continue
    # "ask multi": one question that takes several answers.
    if text.startswith("ask multi"):
        send({"type": "control_request", "request_id": "perm-1", "request": {"subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": {"questions": [
            {"question": "What should we add?", "header": "Scope", "multiSelect": True,
             "options": [{"label": "Unit tests", "description": ""}, {"label": "Docs", "description": ""}, {"label": "Benchmarks", "description": ""}]}]}}})
        continue
    # "ask nothing": a question with no text and no options, which no client shows.
    if text.startswith("ask nothing"):
        send({"type": "control_request", "request_id": "perm-1", "request": {"subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": {"questions": [
            {"question": "", "header": "", "multiSelect": False, "options": []}]}}})
        continue
    # "task" in a delegated result's taskId is not a request to ask.
    if "ask" in text.split("\nTask:\n")[-1] and not text.startswith(("<delegated_task_result", "The delegated task this thread's goal")):
        send({"type": "control_request", "request_id": "perm-1", "request": {"subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": {"questions": [
            {"question": "Which color?", "header": "Color", "multiSelect": False,
             "options": [{"label": "Red", "description": "Warm"}, {"label": "Blue", "description": ""}]}]}}})
        continue
    # "use TOOL" calls that tool; "rate limit" reports a nearly used-up session window.
    if text.startswith("use "):
        tool = text.split()[1]
        tool_input = {"command": "ls"} if tool == "Bash" else {"query": "elixir", "url": "https://example.com"} if tool.startswith("Web") else {"file_path": "a.txt", "content": "a"}
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}u", "role": "assistant", "content": [{"type": "tool_use", "id": f"tool-{turn}", "name": tool, "input": tool_input}]}})
        send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": f"tool-{turn}", "content": "done", "is_error": False}]}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    # FAKE_CLAUDE_GATEWAY_USAGE: a gateway reports zero tokens as a message starts and its
    # counts only as it ends (message_delta). "compact" compacts between the two, so the
    # ending counts are from before the compaction.
    if os.environ.get("FAKE_CLAUDE_GATEWAY_USAGE"):
        zero = {"input_tokens": 0, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0, "output_tokens": 0}
        send({"type": "stream_event", "session_id": session, "event": {"type": "message_start", "message": {"id": f"m{turn}g", "usage": zero}}})
        send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}g", "role": "assistant", "usage": zero, "content": [{"type": "text", "text": "Hello from claude"}]}})
        if "compact" in text:
            send({"type": "system", "subtype": "compact_boundary", "session_id": session, "uuid": f"compact-{turn}",
                  "compact_metadata": {"trigger": "auto", "pre_tokens": 150000, "post_tokens": 5000}})
        send({"type": "stream_event", "session_id": session, "event": {"type": "message_delta", "delta": {"stop_reason": "end_turn"},
              "usage": {"input_tokens": 1200, "cache_creation_input_tokens": 300, "cache_read_input_tokens": 40000, "output_tokens": 80}}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "Hello from claude", "session_id": session,
              "usage": {"input_tokens": 9999, "output_tokens": 999}})
        continue
    if "rate limit" in text:
        send({"type": "rate_limit_event", "session_id": session, "rate_limit_info": {"status": "allowed_warning", "rateLimitType": "five_hour", "utilization": 0.91, "resetsAt": 1790000000}})
        send({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": session})
        continue
    ev = lambda e: send({"type": "stream_event", "session_id": session, "event": e})
    lifecycle("started")
    send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}a", "role": "assistant", "content": [{"type": "thinking", "thinking": "Let me look."}]}})
    send({"type": "assistant", "session_id": session, "message": {"id": f"m{turn}b", "role": "assistant", "content": [{"type": "tool_use", "id": f"tool-{turn}", "name": "Bash", "input": {"command": "ls"}}]}})
    send({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": f"tool-{turn}", "content": "a.txt\n", "is_error": False}]}})
    ev({"type": "message_start", "message": {"id": f"m{process_ids}{turn}c"}})
    ev({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
    for d in ["Hel", "lo from ", "claude"]:
        ev({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": d}})
    ev({"type": "content_block_stop", "index": 0})
    # "cache 1h" or "cache 5m": the answer's request read 139,000 tokens of history from the
    # prompt cache and wrote the rest to a cache that lasts that long, 140,000 in all.
    cached = re.search(r"\bcache (1h|5m)\b", text.split("</conversation_history>")[-1])
    answer = {"usage": {"input_tokens": 10, "cache_read_input_tokens": 139000, "cache_creation_input_tokens": 940, "output_tokens": 50,
                        "cache_creation": {f"ephemeral_{cached.group(1)}_input_tokens": 940}}} if cached else {}
    send({"type": "assistant", "session_id": session, "uuid": f"uuid-{turn}", "message": {"id": f"m{process_ids}{turn}c", "role": "assistant", "content": [{"type": "text", "text": "Hello from claude"}], **answer}})
    # "report your usage": the result carries the turn's token usage.
    usage = {"usage": {"input_tokens": 1000, "output_tokens": 50}} if "report your usage" in text else {}
    # FAKE_CLAUDE_CONTEXT_WINDOW: the result's modelUsage reports that window for the model.
    if os.environ.get("FAKE_CLAUDE_CONTEXT_WINDOW") and "--model" in sys.argv:
        usage["modelUsage"] = {sys.argv[sys.argv.index("--model") + 1]: {"inputTokens": 1000, "outputTokens": 50, "contextWindow": int(os.environ["FAKE_CLAUDE_CONTEXT_WINDOW"])}}
    send({"type": "result", "subtype": "success", "is_error": False, "result": "Hello from claude", "session_id": session, **usage})
    lifecycle("completed")
# Its stdin closed, the process says so in its trace and, with FAKE_CLAUDE_EXIT_DELAY
# (seconds), lingers that long before it exits, as one finishing its work does.
trace({"eof": os.getpid()})
for server in plugin_servers:
    server.terminate()
    server.wait()
if os.environ.get("FAKE_CLAUDE_EXIT_DELAY"):
    time.sleep(float(os.environ["FAKE_CLAUDE_EXIT_DELAY"]))
