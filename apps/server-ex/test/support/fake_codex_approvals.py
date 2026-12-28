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

PERMISSIONS = "item/permissions/requestApproval"
# The open requests for extra permissions: request id -> (its turn, the permissions).
wanted = {}
# The access granted, per turn id, and under "session" what every later turn has too.
granted = {}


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
    if method == PERMISSIONS:
        wanted[request] = (params.get("turnId"), params["permissions"])
    asked[request] = needed
    send({"id": request, "method": method, "params": params})
    return True


# Notes the answer to `request`; for one that asks for extra permissions, says what it grants.
def answered(request, result):
    if request in wanted:
        turn, permissions = wanted.pop(request)
        scope, access = grant(permissions, result)
        granted.setdefault("session" if scope == "session" else turn, []).extend(access)
        return access
    needed = asked.pop(request, [])
    if isinstance(result, dict) and result.get("decision") in FOR_SESSION:
        remembered.update(needed)


# Reads the answer to a request for extra permissions as Codex does
# (`request_permissions_response_from_client_result` in app-server/src/
# bespoke_event_handling.rs, then `intersect_permission_profiles_with_context` in
# sandboxing/src/policy_transforms.rs): one it cannot parse grants nothing, and what was not
# asked for is not granted. Codex also takes a path inside one it asked for; here it is the
# same entry or none.
def grant(permissions, answer):
    try:
        scope = answer.get("scope", "turn")
        given = access(answer["permissions"])
        if scope not in ("turn", "session"):
            return "turn", []
    except (AttributeError, KeyError, TypeError):
        return "turn", []
    asked_for = access(permissions)
    return scope, [one for one in given if one in asked_for]


# The access a permission profile names: "network", and each file entry as [access, path].
def access(profile):
    network, files = profile.get("network"), profile.get("fileSystem")
    names = ["network"] if network is not None and network.get("enabled") is True else []
    if files is None:
        return names
    entries = files.get("entries")
    if entries is None:
        entries = [
            {"access": kind, "path": {"type": "path", "path": path}}
            for kind in ("read", "write")
            for path in files.get(kind) or []
        ]
    return names + [[entry["access"], entry["path"]] for entry in entries]
