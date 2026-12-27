# A scriptable fake `muse` for the Muse Code feature: `--version` and `serve`, which
# speaks the Muse Session Protocol (JSON-RPC 2.0 lines on stdio). FAKE_DIR holds
# `config.json` (read on every command, so a step can change it between turns) and
# gets `log.jsonl`: one `start` line (argv, cwd, pid, selected environment), then
# every message received (`recv`). Sessions are JSON files under FAKE_DIR/sessions:
# `{"history": [user texts], "approvalMode", "modelId", "permissionProfile"}`.
#
# config.json:
#   version   `muse --version` (default "1.4.7")
#   versionExit  `muse --version`'s exit status (default 0)
#   versionError  what `muse --version` says on stderr, instead of a version
#   models    model/list's models (default one Meta model, fake/one)
#   modelListExit  exit instead of answering model/list
#   modelListHeld  model/list is answered once this is gone again
#   refuseStart {message, data, code}: turn/start is refused with that JSON-RPC error
#   refuseModels  model ids Muse will not run: session/start opens on fake/one instead,
#             and session/setModel refuses them
#   overloaded  {method: n}: the first n calls of method are refused as overloaded (-32001)
#   turns     [{"match": substring, "steps": [...]}], first match wins (a conversation
#             handed over with the message is not looked at)
#   context   {"usedTokens", "windowTokens"}: every turn says so as it starts (session/contextUsage).
#             Without it the MC keeps room for an answer it knows nothing of per turn, and
#             leaves the session for a new one after a few
#   refuseDecide  n: the first n answers to a child's request (`childAsk`) are refused
#   refuseCompact  message: session/compact is refused with it
#   noView    "session/start" or "session/resume": says the session's history is unavailable,
#             and nothing is told of a turn in that session
#   signedIn  Muse's own reviewer approves what the session would ask, unless its
#             permissionProfile (session/start, session/resume) is ":ask-me"
#   mismatch  "session/start", "session/resume" or "turn/start": answered under another id
#
# Turn steps: {"text": s}, {"shell": command} and {"edit": path} (asked first unless
# the session allows all; a decline skips the tool; "requirements": n on a shell step
# asks n times, each approval answered by approval/updated naming the next one), {"question": {"header",
# "question", "options"}} (waits for the answer, then says it), {"usage": {...}}
# (session/tokenUsage), {"quota": {...}} (the account's usage/changed), {"contextAfter": {"usedTokens", "windowTokens"}} (session/contextUsage
# once the turn has completed; with "late": true, as the next turn/start arrives), {"childShell": command} (a workflow child asks, offering
# no way to approve unless "approvable", for "requirements" approvals), {"search": query} (a
# web_search tool call; with "open": true it is never reported finished), {"todos": [{"text",
# "status"}]} (session/todoListChanged), {"subagent": {"objective", "role", "progress", "answer",
# "summary", "status", "failure", "progressStatus"}} (a subagent item: started, updated with
# "progress" as its fallbackText (in status "progressStatus", default inProgress), and completed
# with "answer" as its result text, "summary" as its result summary and "status" (default
# completed); no "answer" leaves it running), {"waitInterrupt": true} (until turn/interrupt, or a
# turn/steer, which it takes in as a userMessage item echoing the steer's commandId and
# answers with "steered: <text>"; with "queueSteers" a steer stays queued, never taken in,
# and the wait goes on; SIGUSR1 ends the turn failed, "Something went wrong."), {"fail": error} (the turn ends
# failed with that `error`, e.g. a quota refusal: {"message", "quota": {"limitKind", "resetsAtMs"}}),
# {"retry": {"attempt", "maxAttempts", ...}} (turn/modelRetryScheduled). With "interruptFails" turn/interrupt
# answers an error, with "interruptHangs" it is never answered, and with "interruptIgnored" it is
# answered and the turn goes on. {"ownTurn": {"id", "steps": [...], "held"}} (a turn Muse starts
# by itself once this one has completed, with no user text in the history, under an id of its own
# without "id"; "held" keeps it until SIGCONT, which starts the oldest one held, or else ends the
# wait of the running turn, which goes on). Without a match the reply names the conversation so
# far.
#
# Subagents and workflows that go on after their turn are scripted item by item:
#   {"item": {"as": name, "kind", ...}}  the next revision of the item called `name`: the
#             fields given over those it had (null drops one), under the turn it began in.
#             Its first is item/started, one whose status is not inProgress item/completed
#   {"childAsk": {"as": name, "command", "then": [steps]}}  that item's agent asks to run
#             a command, and `then` follows once Muse has taken an answer
#   {"after": [[steps], ...]}  what comes once the turn is over: each SIGCONT plays the next
#             of these, of the two steps above and "ownTurn"
#
# Turns run one after another: a turn/start that comes while one runs is queued behind it, and
# interrupted there it ends without having started.
import json, os, queue, signal, sys, threading, time, uuid

import fake_death  # dies mid-turn when a step asks it to, on SIGUSR2
import fake_hal_c2_call  # calls a HAL-C2 tool when the prompt asks for it

DIR = os.environ["FAKE_DIR"]
LOG = os.path.join(DIR, "log.jsonl")
CONFIG = os.path.join(DIR, "config.json")
SESSIONS = os.path.join(DIR, "sessions")
ENV_PREFIXES = ("MUSE_", "META_", "HAL_C2_", "FAKE_")
WRITE = threading.Lock()


def log(entry):
    with WRITE:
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
    with WRITE:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()


def notify(method, params):
    if state["unseen"] and state["unseen"] == params.get("sessionId"):
        return
    send({"method": method, "params": params})


def session_path(sid):
    return os.path.join(SESSIONS, sid + ".json")


def load_session(sid):
    try:
        with open(session_path(sid)) as f:
            return json.load(f)
    except OSError:
        return None


# Written whole, so a host killed mid-turn never leaves the next one a torn session.
def save_session(sid, session):
    os.makedirs(SESSIONS, exist_ok=True)
    tmp = "%s.%d.tmp" % (session_path(sid), os.getpid())
    with open(tmp, "w") as f:
        json.dump(session, f)
    os.replace(tmp, session_path(sid))


if "--version" in sys.argv:
    if "versionError" in config():
        print(config()["versionError"], file=sys.stderr)
    else:
        print("muse " + config().get("version", "1.4.7"))
    sys.exit(config().get("versionExit", 0))

log({"start": {
    "argv": sys.argv[1:],
    "cwd": os.getcwd(),
    "pid": os.getpid(),
    "env": {k: v for k, v in os.environ.items() if k.startswith(ENV_PREFIXES)},
}})

state = {"session": None, "turn": None, "late": [], "overloaded": {}, "waiting": [], "held": [],
         "items": {}, "asks": {}, "after": [], "refused": 0, "unseen": None}
# Held while a turn starts or ends, so its turn/completed is out before the next one starts.
TURNS = threading.Lock()
# What the running turn waits on, by its id: decisions, answers, interrupts and steers.
inbox = {}


def put(event):
    events = inbox.get(state["turn"])
    if events:
        events.put(event)


# From threads: the handlers run on the main thread, which may hold the locks they take.
signal.signal(signal.SIGUSR1, lambda *_: threading.Thread(target=put, args=(("fail",),)).start())
signal.signal(signal.SIGCONT, lambda *_: threading.Thread(target=release).start())
# Approvals with requirements still to come: approvalId -> [request, how many].
requirements = {}


def item(turn, kind, status, revision, **fields):
    return dict(fields, itemId=fields.get("itemId") or "item-" + uuid.uuid4().hex[:8],
                turnId=turn, kind=kind, status=status, revision=revision)


def emit_item(sid, method, it):
    notify(method, {"sessionId": sid, "item": it})


def say(sid, turn, text):
    it = item(turn, "agentMessage", "inProgress", 1, text="")
    emit_item(sid, "item/started", it)
    notify("item/delta", {"sessionId": sid, "itemId": it["itemId"], "field": "text", "delta": text})
    emit_item(sid, "item/completed", dict(it, status="completed", revision=2, text=text))


def wait(kinds):
    while True:
        event = inbox[state["turn"]].get()
        if event[0] in kinds:
            return event


def ask(sid, turn, subject, choices, origin=None, count=1):
    approval = "approval-" + uuid.uuid4().hex[:8]
    request = {
        "sessionId": sid, "turnId": turn, "approvalId": approval,
        "currentRequirementId": "req-1", "subject": subject, "availableChoices": choices,
    }
    if origin:
        request["subagentOrigin"] = origin
    requirements[approval] = [request, count]
    notify("approval/requested", request)
    event = wait(("decide", "interrupt"))
    if event[0] == "interrupt":
        return None
    choice = next(c for c in choices if c["choiceId"] == event[1]["choiceId"])
    notify("approval/resolved", {"sessionId": sid, "approvalId": approval, "decision": choice["decision"]})
    return choice["decision"].startswith("approved")


def tool(sid, turn, name, args, output, approved):
    status = "completed" if approved else "declined"
    it = item(turn, "toolCall", "inProgress", 1, tool=name, args=json.dumps(args))
    emit_item(sid, "item/started", it)
    emit_item(sid, "item/completed", dict(it, status=status, revision=2,
                                          visibleOutput=output if approved else None))


def start_turn(sid, turn, text, steps=None):
    with TURNS:
        inbox[turn] = queue.Queue()
        if state["turn"] is not None:
            state["waiting"].append((sid, turn, text, steps))
            return "queued"
        begin(sid, turn, text, steps)
        return "started"


def begin(sid, turn, text, steps):
    state["turn"] = turn
    if "hal-c2" in state.get("servers", {}):
        server = state["servers"]["hal-c2"]
        fake_hal_c2_call.begin(text, server["url"], server["headers"]["Authorization"])
    threading.Thread(target=run_turn, args=(sid, turn, text, steps), daemon=True).start()


def start_own(sid, own):
    turn = own.get("id") or str(uuid.uuid4())
    log({"ownTurn": turn})
    start_turn(sid, turn, None, own["steps"])


def release():
    if state["after"]:
        play(*state["after"].pop(0))
    elif state["held"]:
        start_own(*state["held"].pop(0))
    else:
        put(("go",))


def play(sid, turn, steps):
    for step in steps:
        if "ownTurn" in step:
            start_own(sid, step["ownTurn"])
        elif "item" in step:
            revise(sid, turn, dict(step["item"]))
        else:
            child_ask(sid, dict(step["childAsk"]))


def revise(sid, turn, fields):
    name = fields.pop("as")
    was = state["items"].get(name) or {
        "itemId": "item-" + name, "turnId": turn, "status": "inProgress", "revision": 0}
    it = {k: v for k, v in dict(was, **fields).items() if v is not None}
    it["revision"] = was["revision"] + 1
    state["items"][name] = it
    ended = it["status"] != "inProgress"
    emit_item(sid, "item/completed" if ended else "item/updated" if was["revision"] else "item/started", it)


def child_ask(sid, asked):
    it = state["items"][asked["as"]]
    request = {
        "sessionId": sid, "turnId": it["turnId"], "approvalId": "approval-" + uuid.uuid4().hex[:8],
        "currentRequirementId": "req-1", "subject": {"kind": "shell", "command": asked["command"]},
        "availableChoices": [{"choiceId": "once", "decision": "approved", "scope": "once"},
                             {"choiceId": "reject", "decision": "abort", "scope": "once"}],
        "subagentOrigin": {"agentId": asked.get("agentId") or it.get("subagentId") or it["itemId"]},
    }
    state["asks"][request["approvalId"]] = (it["turnId"], request, asked)
    notify("approval/requested", request)


# The answer to a child's request, which needs no turn to run. Its error, if Muse refuses it.
def child_answer(sid, params, reply):
    turn, request, asked = state["asks"][params["approvalId"]]
    if state["refused"] < config().get("refuseDecide", 0):
        state["refused"] += 1
        return "the agent does not take this answer"
    del state["asks"][params["approvalId"]]
    choice = next(c for c in request["availableChoices"] if c["choiceId"] == params["choiceId"])
    reply({})
    notify("approval/resolved", {"sessionId": sid, "approvalId": params["approvalId"],
                                 "decision": choice["decision"]})
    log({"tool": {"name": "shell", "approved": choice["decision"] == "approved", "asked": True}})
    play(sid, turn, asked.get("then", []))


def interrupt(sid, turn):
    with TURNS:
        waiting = [t for t in state["waiting"] if t[1] == turn]
        if waiting:
            state["waiting"].remove(waiting[0])
            notify("turn/completed", {"sessionId": sid, "turnId": turn, "terminal": "cancelled"})
        elif turn in inbox:
            inbox[turn].put(("interrupt",))


# Muse's own reviewer decides, not the user.
def unviewed(method):
    # What the reply to `method` says of a history it cannot show (`noView`, of every session
    # or in the session's own file).
    if config().get("noView") != method and not load_session(state["session"]).get("noView"):
        return {}
    state["unseen"] = state["session"]
    return {"history": {"items": None, "noneReason": "projectionUnavailable"}}


def reviewed(sid):
    return bool(config().get("signedIn")) and load_session(sid).get("permissionProfile") != ":ask-me"


def run_turn(sid, turn, text, steps):
    history = load_session(sid)["history"]
    if text is not None:
        save_session(sid, dict(load_session(sid), history=history + [text]))
    # Read per step: the MC can change the session's approval mode mid-turn.
    def allows():
        return load_session(sid).get("approvalMode") == "allowAll"
    notify("turn/started", {"sessionId": sid, "turnId": turn})
    if config().get("context"):
        notify("session/contextUsage", dict(config()["context"], sessionId=sid))
    if steps is None:
        asked = text.split("</conversation_history>")[-1]
        steps = next((t["steps"] for t in config().get("turns", []) if t["match"] in asked), None)
    if steps is None:
        steps = [{"text": "Reply to %s after [%s]" % (text, " | ".join(history))}]
    terminal = "completed"
    error = None
    after = []
    own = []
    for step in steps:
        if "fail" in step:
            terminal = "failed"
            error = step["fail"]
            break
        if "text" in step:
            say(sid, turn, step["text"])
        elif "shell" in step:
            allow = allows() or reviewed(sid)
            approved = allow or ask(sid, turn, {"kind": "shell", "command": step["shell"]}, [
                {"choiceId": "once", "decision": "approved", "scope": "once"},
                {"choiceId": "session", "decision": "approvedForSession", "scope": "session"},
                {"choiceId": "reject", "decision": "abort", "scope": "once"},
            ], count=step.get("requirements", 1))
            if approved is None:
                terminal = "cancelled"
                break
            log({"tool": {"name": "shell", "approved": approved, "asked": not allow}})
            tool(sid, turn, "shell", {"command": step["shell"]}, "ok", approved)
        elif "edit" in step:
            allow = allows()
            approved = allow or ask(sid, turn, {"kind": "fileAccess", "access": "write", "path": step["edit"]}, [
                {"choiceId": "allow", "decision": "approved", "scope": "once"},
                {"choiceId": "deny", "decision": "denied", "scope": "once"},
            ])
            if approved is None:
                terminal = "cancelled"
                break
            log({"tool": {"name": "edit", "approved": approved, "asked": not allow}})
            tool(sid, turn, "edit", {"file_path": step["edit"], "content": "edited"}, "edited", approved)
        elif "search" in step:
            it = item(turn, "toolCall", "inProgress", 1, tool="web_search",
                      args=json.dumps({"query": step["search"]}))
            emit_item(sid, "item/started", it)
            if not step.get("open"):
                emit_item(sid, "item/completed", dict(
                    it, status="completed", revision=2,
                    visibleOutput=json.dumps({"results": []})))
        elif "question" in step:
            q = step["question"]
            notify("userInput/requested", {
                "sessionId": sid, "turnId": turn, "userInputId": "input-1",
                "questions": [{"id": "q1", "header": q.get("header"), "question": q["question"],
                               "options": [{"label": o} for o in q["options"]],
                               "selection": {"mode": "single"}}],
            })
            event = wait(("answer", "interrupt"))
            if event[0] == "interrupt":
                terminal = "cancelled"
                break
            answer = event[1]["answers"][0]
            notify("userInput/settled", {"sessionId": sid, "userInputId": "input-1"})
            say(sid, turn, "Picked %s." % (answer.get("selectedLabel") or answer.get("freeText")))
        elif "childShell" in step:
            choices = [{"choiceId": "reject", "decision": "abort", "scope": "once"}]
            if step.get("approvable"):
                choices.insert(0, {"choiceId": "once", "decision": "approved", "scope": "once"})
            approved = ask(sid, turn, {"kind": "shell", "command": step["childShell"]},
                           choices, {"agentId": "child-1"}, count=step.get("requirements", 1))
            if approved is None:
                terminal = "cancelled"
                break
            log({"tool": {"name": "shell", "approved": approved, "asked": True}})
        elif "subagent" in step or "subagents" in step:
            # Several run at once: each starts, then each progresses, then each ends. One
            # with "itemId" keeps that id; one "seenEnded" is sent only as it ends, its
            # progress on the ended item.
            subs = step.get("subagents") or [step["subagent"]]
            its = []
            for sub in subs:
                it = item(turn, "subagent", "inProgress", 1, itemId=sub.get("itemId"),
                          subagentId="sub-" + uuid.uuid4().hex[:8],
                          objective=sub["objective"], role=sub.get("role", "worker"),
                          controlStatus="starting", childSessionId="child-" + uuid.uuid4().hex[:8])
                if not sub.get("seenEnded"):
                    emit_item(sid, "item/started", it)
                its.append(it)
            for i, sub in enumerate(subs):
                if sub.get("progress"):
                    its[i] = dict(its[i], revision=2, controlStatus="running",
                                  status=sub.get("progressStatus", "inProgress"),
                                  fallbackText=sub["progress"])
                    if not sub.get("seenEnded"):
                        emit_item(sid, "item/updated", its[i])
            for it, sub in zip(its, subs):
                if "answer" in sub:
                    emit_item(sid, "item/completed", dict(
                        it, revision=3, status=sub.get("status", "completed"),
                        controlStatus="resultReady", failureReason=sub.get("failure"),
                        result={"summary": sub.get("summary", ""), "text": sub["answer"],
                                "artifactRefs": [], "evidenceRefs": []}))
        elif "item" in step or "childAsk" in step:
            play(sid, turn, [step])
        elif "after" in step:
            state["after"] += [(sid, turn, steps) for steps in step["after"]]
        elif "todos" in step:
            notify("session/todoListChanged", {"sessionId": sid, "items": step["todos"]})
        elif "contextAfter" in step and step.get("late"):
            state["late"].append(step["contextAfter"])
        elif "contextAfter" in step:
            after.append(step["contextAfter"])
        elif "usage" in step:
            notify("session/tokenUsage", {"sessionId": sid, "turnId": turn, "usage": step["usage"]})
        elif "quota" in step:
            notify("usage/changed", step["quota"])
        elif "ownTurn" in step:
            own.append(step["ownTurn"])
        elif "retry" in step:
            notify("turn/modelRetryScheduled", dict(
                {"sessionId": sid, "turnId": turn, "nextAttempt": step["retry"]["attempt"] + 1,
                 "retryDelayMs": 2000, "sourceRange": {"first": {"id": "event-1"}}}, **step["retry"]))
        elif "waitInterrupt" in step:
            event = wait(("interrupt", "steer", "fail", "go"))
            while event[0] == "steer" and event[3]:
                event = wait(("interrupt", "steer", "fail", "go"))
            if event[0] == "go":
                continue
            if event[0] == "interrupt":
                terminal = "cancelled"
                break
            if event[0] == "fail":
                terminal = "failed"
                error = {"kind": "modelError", "message": "Something went wrong."}
                break
            took = item(turn, "userMessage", "completed", 1, text=event[1],
                        commandId=event[2], steered=True)
            emit_item(sid, "item/completed", took)
            say(sid, turn, "steered: " + event[1])
    # The MC may start the next turn, and a test release a held one, as soon as it sees this one end.
    state["held"] += [(sid, turn) for turn in own if turn.get("held")]
    with TURNS:
        state["turn"] = None
        inbox.pop(turn)
        notify("turn/completed", {"sessionId": sid, "turnId": turn, "terminal": terminal,
                                  **({"error": error} if error else {})})
        for usage in after:
            notify("session/contextUsage", dict(usage, sessionId=sid))
        if state["waiting"]:
            begin(*state["waiting"].pop(0))
    for turn in own:
        if not turn.get("held"):
            start_own(sid, turn)


def compact(sid, command):
    it = item(command, "compaction", "inProgress", 1)
    emit_item(sid, "item/started", it)
    emit_item(sid, "item/completed", dict(it, status="completed", revision=2, outcome="compacted"))


def handle(msg):
    method, params, mid = msg.get("method"), msg.get("params") or {}, msg.get("id")

    def reply(result):
        send({"id": mid, "result": result})

    def error(code, message, data=None):
        send({"id": mid, "error": {"code": code, "message": message, "data": data}})

    if mid is None:
        return
    sid = state["session"]

    def answered(id):
        return "other-" + id if config().get("mismatch") == method else id

    refused = state["overloaded"].get(method, 0)
    refuse = config().get("refuseStart")
    if method == "turn/start" and refuse:
        return error(refuse.get("code", -32020), refuse["message"], refuse.get("data"))
    if refused < config().get("overloaded", {}).get(method, 0):
        state["overloaded"][method] = refused + 1
        return error(-32001, "overloaded")

    if method == "initialize":
        requested = params.get("capabilities", {}).get("requestedCapabilities", [])
        reply({"schema": {"version": 1}, "grantedCapabilities": requested})
    elif method == "model/list" and config().get("modelListExit"):
        os._exit(1)
    elif method == "model/list":
        while config().get("modelListHeld"):
            time.sleep(0.02)
        models = config().get("models", [{"modelId": "fake/one", "providerId": "meta",
                                          "displayLabel": "Fake One", "isDefault": True}])
        reply({"models": models, "providerId": "meta", "source": "fake"})
    elif method == "session/start":
        sid = params["sessionId"]
        state["session"] = sid
        state["servers"] = (params.get("config") or {}).get("mcpServers") or {}
        model = params.get("modelId")
        model = "fake/one" if not model or model in config().get("refuseModels", []) else model
        save_session(sid, {"history": [], "approvalMode": params.get("approvalMode"), "modelId": model,
                           "permissionProfile": params.get("permissionProfile")})
        reply(dict(unviewed(method), session={"sessionId": answered(sid), "modelId": model}))
    elif method == "session/resume":
        session = load_session(params["sessionId"])
        if session is None:
            return error(-32004, "session not found", {"kind": "sessionNotFound"})
        state["session"] = params["sessionId"]
        if params.get("permissionProfile"):
            save_session(state["session"], dict(session, permissionProfile=params["permissionProfile"]))
        reply(dict(unviewed(method), session={"sessionId": answered(params["sessionId"]),
                                              "modelId": session.get("modelId")}))
    elif method == "session/setApprovalMode":
        session = load_session(sid)
        session["approvalMode"] = params["mode"]
        save_session(sid, session)
        reply({})
    elif method == "session/setModel" and params["model"]["modelId"] in config().get("refuseModels", []):
        return error(-32000, "model not available")
    elif method == "session/setModel":
        session = load_session(sid)
        session["modelId"] = params["model"]["modelId"]
        save_session(sid, session)
        reply({})
    elif method == "turn/start":
        turn = params["commandId"]
        text = "".join(p.get("text", "") for p in params["input"] if p["type"] == "text")
        # The last turn's usage, as Muse sends it while the MC is starting this one.
        for usage in state["late"]:
            notify("session/contextUsage", dict(usage, sessionId=sid))
        state["late"] = []
        reply({"commandId": turn, "turnId": answered(turn), "status": "accepted",
               "disposition": "started" if state["turn"] is None else "queued"})
        start_turn(sid, turn, text)
    elif method == "turn/steer":
        if state["turn"] != params.get("expectedTurnId"):
            return error(-32010, "no such turn")
        text = "".join(p.get("text", "") for p in params["input"] if p["type"] == "text")
        queued = bool(config().get("queueSteers"))  # before a test that waits for the reply clears it
        reply({"turnId": state["turn"]})
        put(("steer", text, params.get("commandId"), queued))
    elif method == "turn/interrupt" and config().get("interruptFails"):
        error(-32603, "internal error")
    elif method == "turn/interrupt" and config().get("interruptHangs"):
        pass
    elif method == "turn/interrupt" and config().get("interruptIgnored"):
        reply({})
    elif method == "turn/interrupt":
        reply({})
        interrupt(sid, params.get("turnId"))
    elif method == "approval/decide" and params.get("approvalId") in state["asks"]:
        refusal = child_answer(sid, params, reply)
        if refusal:
            error(-32012, refusal)
    elif method == "approval/decide":
        request, count = requirements.get(params.get("approvalId"), (None, 1))
        if request and params.get("requirementId") != request["currentRequirementId"]:
            return error(-32011, "not the current requirement")
        choice = request and next(c for c in request["availableChoices"]
                                  if c["choiceId"] == params["choiceId"])
        if count > 1 and choice["decision"].startswith("approved"):
            # The next requirement goes out before the decision is acknowledged.
            request = dict(request, currentRequirementId="req-%d" % (int(request["currentRequirementId"][4:]) + 1))
            requirements[params["approvalId"]] = [request, count - 1]
            notify("approval/updated", request)
            return reply({})
        requirements.pop(params.get("approvalId"), None)
        reply({})
        if request:  # not one of the fake's own: no turn waits on it
            put(("decide", params))
    elif method == "userInput/answer":
        reply({})
        put(("answer", params))
    elif method == "session/compact" and config().get("refuseCompact"):
        error(-32013, config()["refuseCompact"], {"kind": "sessionBusy"})
    elif method == "session/compact":
        reply({"status": "accepted"})
        compact(sid, params["commandId"])
    else:
        error(-32601, "method not found: %s" % method)


for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    log({"recv": msg})
    handle(msg)
