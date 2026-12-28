# What the fake `codex app-server` (fake_codex.py) remembers of the approvals answered for
# the session, as Codex does at rust-v0.166.0: `with_cached_approval` in
# codex-rs/core/src/tools/sandboxing.rs for commands and patches, and
# `session_approved_hosts` in core/src/tools/network_approval.rs for hosts. It is kept for
# as long as the process runs, whatever approval policy or sandbox a later turn has.
import json, os

FOR_SESSION = ("acceptForSession", "approved_for_session")
# What says which request it is and not what it is for, so no part of a command's key.
IDS = ("threadId", "conversationId", "turnId", "itemId", "callId", "approvalId", "startedAtMs", "reason")

remembered = set()
# The open requests an answer can have remembered: request id -> what it asks for.
asked = {}


# A command is known by itself and its folder, a patch by each file it changes, a host by its
# name. Input to a running command, and a patch Codex gives a reason for, are asked every time.
def keys(method, params, paths):
    thread = params.get("threadId") or params.get("conversationId")
    if params.get("networkApprovalContext"):
        return [(thread, "host", params["networkApprovalContext"]["host"])]
    if params.get("kind") == "writeStdin":
        return []
    if method in ("item/commandExecution/requestApproval", "execCommandApproval"):
        command = {name: value for name, value in params.items() if name not in IDS}
        return [(thread, "command", os.getcwd(), json.dumps(command, sort_keys=True))]
    if method in ("item/fileChange/requestApproval", "applyPatchApproval") and not params.get("reason"):
        return [(thread, "file", path) for path in paths]
    return []


# Sends the approval request, unless all it asks for was allowed for the session: then
# nothing is sent, and False says to go on as if it had been accepted.
def ask(send, request, method, params, paths=()):
    needed = keys(method, params, paths)
    if needed and remembered.issuperset(needed):
        return False
    asked[request] = needed
    send({"id": request, "method": method, "params": params})
    return True


def answered(request, result):
    needed = asked.pop(request, [])
    if isinstance(result, dict) and result.get("decision") in FOR_SESSION:
        remembered.update(needed)
