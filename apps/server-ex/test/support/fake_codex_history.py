# What a thread of the fake `codex app-server` (fake_codex.py) holds, while
# FAKE_CODEX_IN_PLACE and FAKE_SESSIONS are set: the thread's rollout is its history, a
# rewind cuts it there and the thread keeps its id, as Codex does, and what is injected
# into the thread or steered into its turn is part of it. "where are we" then answers
# with all of it.
#
# - thread/revert cuts it before the turn named, which the thread must have. What was
#   injected before that turn began stays.
# - thread/rollback counts the user's messages from the end, a steer being one, and
#   cuts before the last one counted. More than it holds cuts before the first.
#
# FAKE_CODEX_NO_INJECT is an app-server from before thread/inject_items (0.121).
#
# A conversation injected (`<external_conversation>`) is also kept until the next turn, in
# front of whose prompt `with_given` puts it: all that turn has of the thread before it.
import json, os, re

IN_PLACE = bool(os.environ.get("FAKE_CODEX_IN_PLACE") and os.environ.get("FAKE_SESSIONS"))


given = []


def took(params):
    texts = [part["text"] for item in params["items"] for part in item.get("content", [])]
    if any(text.startswith("<external_conversation>") for text in texts):
        given.extend(re.sub(r"\A<external_conversation>(.*)</external_conversation>\Z", r"\1", text, flags=re.S)
                     for text in texts)


# A turn's input with what was given ahead of its first text, which is then forgotten.
def with_given(turn_input):
    ahead, given[:] = list(given), []
    texts = [at for at, part in enumerate(turn_input) if part.get("type") == "text"]
    if not ahead or not texts:
        return turn_input
    first = turn_input[texts[0]]
    whole = {**first, "text": "\n\n".join(ahead + [first["text"]])}
    return turn_input[:texts[0]] + [whole] + turn_input[texts[0] + 1:]


def message(role, text):
    return {"type": "response_item", "payload": {
        "type": "message", "role": role, "content": [{"type": "input_text", "text": text}]}}


def said(records):
    return [r["payload"]["content"][0]["text"] for r in records
            if r.get("type") == "response_item" and r["payload"].get("type") == "message"]


def users(records):
    return [at for at, r in enumerate(records)
            if r.get("type") == "response_item" and r["payload"].get("role") == "user"]


def cut_at(method, params, records):
    if method == "thread/revert":
        for at, r in enumerate(records):
            if r.get("type") == "turn_context" and r["payload"].get("turn_id") == params["beforeTurnId"]:
                return at
        return None
    held = users(records)
    return held[-min(params["numTurns"], len(held))] if held else len(records)


def refused(mid, text):
    return {"id": mid, "error": {"code": -32600, "message": text}}


# The answer to `method` when it reads or changes what the thread holds, or None. `rollout`
# is the thread's rollout, open to read and append.
def answer(mid, method, params, rollout, thread_id):
    if method == "thread/inject_items" and os.environ.get("FAKE_CODEX_NO_INJECT"):
        return refused(mid, "Invalid request: unknown variant `thread/inject_items`, expected one of `initialize`, `turn/start`")
    if not IN_PLACE or method not in ("thread/revert", "thread/rollback", "thread/inject_items"):
        return None
    if params["threadId"] != thread_id:
        return refused(mid, f"thread not found: {params['threadId']}")
    if method == "thread/inject_items":
        took(params)
        for item in params["items"]:
            rollout.write(json.dumps({"type": "response_item", "payload": item}) + "\n")
        rollout.flush()
        return {"id": mid, "result": {}}
    rollout.seek(0)
    records = [json.loads(line) for line in rollout if line.strip()]
    at = cut_at(method, params, records)
    if at is None:
        return refused(mid, f"turn not found: {params['beforeTurnId']}")
    rollout.truncate(0)
    for record in records[:at]:
        rollout.write(json.dumps(record) + "\n")
    rollout.flush()
    return {"id": mid, "result": {"thread": {"id": thread_id, "turns": []}}}
