# Codex's own goal for the fake app-server (`thread/goal/get|set|clear`), imported by
# fake_codex.py. One goal per process. FAKE_CODEX_GOAL seeds it (JSON
# {"objective", "status"}). While the goal is active Codex works toward it in turns of
# its own: one starts when the goal becomes active with no turn running, and another
# each time a turn completes, FAKE_CODEX_GOAL_TURNS (default 2) of them in all, the
# last marking the goal complete. FAKE_CODEX_GOAL_STALL: Codex never starts one.
# FAKE_CODEX_GOAL_ANSWER_LAST: a goal's answer comes after what Codex does for it.
# FAKE_CODEX_GOAL_FINISH_FIRST: setting the goal active reports it complete before the
# answer, which still shows it active, as a Codex that finished the goal first would.
# FAKE_CODEX_GOAL_DONE_BEFORE_STOP: clearing or pausing the goal reports it complete
# before the answer, as a Codex that finished it just before the user's command would
# (a clear's own report then comes ahead of the answer too).
# FAKE_CODEX_GOAL_REFUSE: while this file exists, setting the goal active is refused.
# FAKE_CODEX_GOAL_GATED: the goal's first turn starts a command left running in the
# background (cmd-goal-bg) and ends once the gate file "goal-first-turn" exists; each
# turn Codex then starts for the goal waits for the gate file "goal-turn-N" before it
# starts and stays running, taking steers, until "goal-turn-N-done" exists. One whose
# gate is open already starts at once, ahead of anything the MC says to the last turn's end.
# A first turn whose prompt does not say the goal is set already reads as a request to
# create it: Codex calls its own create_goal tool, which refuses a second goal.
# FAKE_CODEX_GOAL_BACKGROUND: the goal's first turn starts that command too, and ends
# as any other turn does.
import json, os, threading, time

MAX_OBJECTIVE = 4000

_send = None
_wait = None
goal = None
running = False
goal_turns = 0
first_played = False

# `wait(ctx)` makes ctx the running turn a steer reaches.
def setup(send, wait=None):
    global _send, _wait, goal
    _send = send
    _wait = wait
    seed = os.environ.get("FAKE_CODEX_GOAL")
    if seed:
        goal = _goal(**json.loads(seed))

def _goal(objective, status="active"):
    now = int(time.time())
    return {"threadId": None, "objective": objective, "status": status, "tokensUsed": 0,
            "tokenBudget": None, "timeUsedSeconds": 0, "createdAt": now, "updatedAt": now}

def _updated(thread, turn=None):
    _send({"method": "thread/goal/updated",
           "params": {"threadId": thread, "turnId": turn, "goal": {**goal, "threadId": thread}}})

def _done(thread):
    global goal
    goal = {**goal, "status": "complete", "updatedAt": int(time.time())}
    _updated(thread)

def request(mid, method, params):
    global goal
    thread = params.get("threadId")
    if method == "thread/goal/get":
        _send({"id": mid, "result": {"goal": goal and {**goal, "threadId": thread}}})
    elif method == "thread/goal/clear":
        cleared = goal is not None
        early = cleared and os.environ.get("FAKE_CODEX_GOAL_DONE_BEFORE_STOP")
        if early:
            _done(thread)
        goal = None
        if early:
            _send({"method": "thread/goal/cleared", "params": {"threadId": thread}})
        _send({"id": mid, "result": {"cleared": cleared}})
        if cleared and not early:
            _send({"method": "thread/goal/cleared", "params": {"threadId": thread}})
    elif method == "thread/goal/set":
        objective = params.get("objective")
        if objective is not None and len(objective) > MAX_OBJECTIVE:
            _send({"id": mid, "error": {"code": -32600, "message": f"goal objective must be at most {MAX_OBJECTIVE} characters"}})
            return
        refuse = os.environ.get("FAKE_CODEX_GOAL_REFUSE")
        if params.get("status") == "active" and refuse and os.path.exists(refuse):
            _send({"id": mid, "error": {"code": -32603, "message": "failed to update the goal"}})
            return
        if objective is not None:
            goal = _goal(objective, params.get("status") or "active")
        elif goal is None:
            _send({"id": mid, "error": {"code": -32600, "message": "thread has no goal"}})
            return
        elif params.get("status"):
            if params["status"] == "paused" and os.environ.get("FAKE_CODEX_GOAL_DONE_BEFORE_STOP"):
                _done(thread)
            goal = {**goal, "status": params["status"], "updatedAt": int(time.time())}
        if os.environ.get("FAKE_CODEX_GOAL_FINISH_FIRST") and goal["status"] == "active":
            answer = {**goal, "threadId": thread}
            goal = {**goal, "status": "complete", "updatedAt": int(time.time())}
            _updated(thread)
            _send({"id": mid, "result": {"goal": answer}})
            return
        answer = {"id": mid, "result": {"goal": {**goal, "threadId": thread}}}
        # FAKE_CODEX_GOAL_ANSWER_LAST: what Codex says and does after its answer is all
        # written before it, so the MC holds it all by the time it reads the answer.
        last = os.environ.get("FAKE_CODEX_GOAL_ANSWER_LAST")
        if not last:
            _send(answer)
        _updated(thread)
        if goal["status"] == "active" and not running:
            _goal_turn(thread)
        if last:
            _send(answer)
    else:
        _send({"id": mid, "error": {"code": -32601, "message": method}})

def _gate(name):
    path = os.path.join(os.environ["FAKE_CODEX_GATE"], name)
    deadline = time.time() + 120
    while not os.path.exists(path):
        if time.time() > deadline:
            return False
        time.sleep(0.01)
    return True

# Called once a turn/start's turn has started. True when it played the turn here: the
# goal's first, gated turn (FAKE_CODEX_GOAL_GATED).
def turn(ctx, text):
    global first_played
    if goal is None or goal["status"] == "complete" or first_played:
        return False
    if "working toward this goal" in text and "already set" not in text:
        _send({"method": "item/completed", "params": {**ctx, "item": {
            "type": "dynamicToolCall", "id": f"create-goal-{ctx['turnId']}", "tool": "create_goal",
            "arguments": {"objective": goal["objective"]}, "status": "failed", "success": False,
            "contentItems": [{"type": "inputText", "text": "this thread already has a goal"}]}}})
    gated = os.environ.get("FAKE_CODEX_GOAL_GATED")
    if not gated and not os.environ.get("FAKE_CODEX_GOAL_BACKGROUND"):
        return False
    first_played = True
    _send({"method": "item/started", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-goal-bg", "command": "npm test -- --watch", "processId": "4276", "source": "unifiedExecStartup", "status": "inProgress"}}})
    if not gated:
        return False
    def finish():
        if _gate("goal-first-turn"):
            _send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "completed"}}})
    _wait(ctx)
    threading.Thread(target=finish, daemon=True).start()
    return True

# Called with every message the fake sends, after it is written.
def sent(msg):
    global running
    method = msg.get("method")
    if method == "turn/started":
        running = True
    elif method == "turn/completed":
        running = False
        params = msg["params"]
        if params["turn"].get("status") == "completed" and goal and goal["status"] == "active":
            _goal_turn(params["threadId"])

def _goal_turn(thread):
    global goal, goal_turns
    if os.environ.get("FAKE_CODEX_GOAL_STALL") or goal_turns >= int(os.environ.get("FAKE_CODEX_GOAL_TURNS", "2")):
        return
    goal_turns += 1
    turn = f"goal-turn-{goal_turns}"
    ctx = {"threadId": thread, "turnId": turn}
    if os.environ.get("FAKE_CODEX_GOAL_GATED"):
        opened = os.path.exists(os.path.join(os.environ["FAKE_CODEX_GATE"], turn))
        if opened:
            _start_gated(ctx)
        threading.Thread(target=_gated_turn, args=(ctx, opened), daemon=True).start()
        return
    _send({"method": "turn/started", "params": {**ctx, "turn": {"id": turn, "status": "inProgress"}}})
    item = f"msg-{turn}"
    text = f"Working toward the goal ({goal_turns})"
    _send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": item, "text": ""}}})
    _send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": item, "text": text}}})
    if goal_turns >= int(os.environ.get("FAKE_CODEX_GOAL_TURNS", "2")):
        goal = {**goal, "status": "complete", "updatedAt": int(time.time())}
        _updated(thread, turn)
    _send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn, "status": "completed"}}})

def _start_gated(ctx):
    _send({"method": "turn/started", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "inProgress"}}})
    _wait(ctx)

def _gated_turn(ctx, started):
    turn = ctx["turnId"]
    if not started:
        if not _gate(turn) or goal is None or goal["status"] != "active":
            return
        _start_gated(ctx)
    if _gate(f"{turn}-done"):
        _send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn, "status": "completed"}}})
