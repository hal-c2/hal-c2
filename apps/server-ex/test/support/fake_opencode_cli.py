# OpenCode's session commands for `fake_acp.py`, over the sessions in FAKE_ACP_SESSIONS:
# `<id>.json` holds a session's messages and `<id>.dir` the directory it belongs to.
#
# FAKE_ACP_VERSION picks the program. OpenCode 1 ("1.18.0", also without it) says
# `export <id>` and `import <file>`; OpenCode 2 ("2.x") says `session export <id>` and
# `session import <file>`. Each refuses the other's with its usage, writes sessions in a
# shape of its own and cannot read the other's. Both say `session delete <id>`, and
# OpenCode 1 answers the one query the MC asks with `db <query> --format json`. As the
# real ones do (1.19.0 and 2.4.5):
#   * an import belongs to the directory it runs in;
#   * importing a session that is already there exits 0. OpenCode 1 moves it to the
#     directory and adds the messages it lacks; OpenCode 2 leaves it, says so on stderr;
#   * OpenCode 1 stores an import piece by piece, OpenCode 2 all of it or nothing;
#   * OpenCode 1 loses the end of a large export written to a pipe, and exits 0;
#   * an export writes to stderr too.
#
# FAKE_OPENCODE_FAULT breaks commands, one or several with a comma between: "half" (an
# import stops part way and exits 1: OpenCode 1 has by then moved the session here and
# stored one message, OpenCode 2 nothing), "late" (an import stores the whole session but
# exits 1 without saying so, as when OpenCode 2 loses its server's answer), "short" (an
# import keeps only the first message, and says it imported the session), "elsewhere" (an
# import belongs to another directory, exits 0), "taken" (an import says the session exists
# and exits 0, but it does not: OpenCode 2 does when a message id is taken), "locked" (an
# export and a query fail for a reason that is not the session missing) or "forgets" (an
# export says a session it holds is missing, until an import: OpenCode 1 says so whenever it
# cannot read one).
#
# Every command is added to commands.jsonl as {argv, cwd, out} (out: the mode of the file
# stdout goes to, null for a pipe), and an import to imports.jsonl as {id, directory, cwd,
# file, mode}.
import json, os, re, stat, sys

STORE = os.environ.get("FAKE_ACP_SESSIONS") or ""
TWO = os.environ.get("FAKE_ACP_VERSION", "").startswith("2.")
FAULTS = os.environ.get("FAKE_OPENCODE_FAULT", "").split(",")
PIPE_KEEPS = 131072

def path(sid, extension):
    return os.path.join(STORE, sid + extension)

def log(name, entry):
    with open(os.path.join(STORE, name), "a") as f:
        f.write(json.dumps(entry) + "\n")

def end(code, said="", err=""):
    data = said.encode()
    if not TWO and stat.S_ISFIFO(os.fstat(1).st_mode):
        data = data[:PIPE_KEEPS]
    sys.stdout.buffer.write(data)
    sys.stdout.flush()
    sys.stderr.write(err)
    sys.exit(code)

def keep(sid, messages, directory):
    with open(path(sid, ".json"), "w") as f:
        json.dump(messages, f)
    with open(path(sid, ".dir"), "w") as f:
        f.write(directory)

def held(sid):
    try:
        with open(path(sid, ".json")) as f, open(path(sid, ".dir")) as d:
            return json.load(f), d.read()
    except OSError:
        return None

def export(sid):
    said = "" if TWO else "Exporting session: %s\n" % sid
    if "locked" in FAULTS:
        end(1, err=said + "database is locked\n")
    forgot = "forgets" in FAULTS and not os.path.exists(os.path.join(STORE, "imports.jsonl"))
    if forgot or not held(sid):
        end(1, err=said + "Session not found: %s\n" % sid)
    messages, directory = held(sid)
    if TWO:
        info = {"id": sid, "projectID": "global", "location": {"directory": directory}}
        messages = [{"id": m["info"]["id"], "type": m["info"]["role"],
                     "text": "".join(p["text"] for p in m["parts"])} for m in messages]
        said = "Warning: the background service has another version. Continuing anyway.\n"
    else:
        info = {"id": sid, "slug": "calm-otter", "directory": directory}
    end(0, json.dumps({"info": info, "messages": messages}, indent=2) + "\n", said)

def import_(file):
    with open(file) as f:
        data = json.load(f)
    info, messages = data["info"], data["messages"]
    sid, cwd = info["id"], os.getcwd()
    log("imports.jsonl", {
        "id": sid, "directory": info["location"]["directory"] if "location" in info else info["directory"],
        "cwd": cwd, "file": file, "mode": stat.S_IMODE(os.stat(file).st_mode)})
    if TWO:
        if any("info" in m for m in messages) or "location" not in info:
            end(1, err="Failed to import session: Bad Request\n")
        if "half" in FAULTS:
            end(1, err="Failed to import session: Internal Server Error\n")
        if held(sid) or "taken" in FAULTS:
            end(0, err="Session already exists\n")
        messages = [{"info": {"id": m["id"], "role": m["type"], "sessionID": sid},
                     "parts": [{"type": "text", "text": m["text"]}]} for m in messages]
    else:
        if "slug" not in info:
            end(1, err="Error: Unexpected error\n\nMissing key\n  at [\"slug\"]\n")
        had = held(sid)[0] if held(sid) else []
        ids = [m["info"]["id"] for m in had]
        lacks = [m for m in messages if m["info"]["id"] not in ids]
        messages = had + (lacks[:1] if "half" in FAULTS else lacks)
    if "short" in FAULTS:
        messages = messages[:1]
    keep(sid, messages, os.path.dirname(cwd) if "elsewhere" in FAULTS else cwd)
    if "half" in FAULTS or "late" in FAULTS:
        end(1, err="Error: Unexpected error\n")
    end(0, "Imported session: %s\n" % sid)

def query(sql):
    if "locked" in FAULTS:
        end(1, err="Error: Unexpected error\n\ndatabase is locked\n")
    asked = re.fullmatch(r"SELECT id FROM session WHERE id = '([^']*)'", sql)
    if not asked:
        end(1, err="Error: Unexpected error\n\nFailed query: %s\n" % sql)
    end(0, json.dumps([{"id": asked[1]}] if held(asked[1]) else [], indent=2) + "\n")

def delete(sid):
    if not held(sid):
        end(1, err="Session not found: %s\n" % sid)
    os.remove(path(sid, ".json"))
    os.remove(path(sid, ".dir"))
    end(0, "Session %s deleted\n" % sid)

def run(argv):
    os.makedirs(STORE, exist_ok=True)
    out = os.fstat(1).st_mode
    log("commands.jsonl", {"argv": argv, "cwd": os.getcwd(),
                           "out": stat.S_IMODE(out) if stat.S_ISREG(out) else None})
    own = argv[1:] if TWO and argv[0] == "session" else argv
    if argv[:2] == ["session", "delete"] and len(argv) == 3:
        delete(argv[2])
    if not TWO and argv[:1] == ["db"] and argv[2:] == ["--format", "json"]:
        query(argv[1])
    if len(own) == 2 and own[0] in ("export", "import") and (len(argv) == 3) == TWO:
        (export if own[0] == "export" else import_)(own[1])
    end(1, "USAGE\n  opencode <subcommand> [flags]\n",
        "ERROR\n  Unexpected positional argument: \"%s\"\n" % argv[-1])
