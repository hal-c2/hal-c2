#!/usr/bin/env python3
# A fake Ljós Studio (`studio`) for the Ljós Studio plugin's scenarios, as CI has
# no Studio. `studio --mcp [--caps LIST] [--ljos FILE] DIR` serves the few MCP
# tools the plugin's page calls, on stdio, one JSON-RPC message per line, and
# exits when its input closes. `studio [--ljos FILE] DIR` (no --mcp) is Studio's
# window: it only records that it opened.
#
# Every start appends a line to $FAKE_STUDIO_LOG, when set: {"argv", "cwd"}.
#
#   project_open {}                    {project, documents}: DIR's *.qml and *.ljos
#   review {action: "list", open?}     {comments}: DIR/.studio/review.json's list
#                                      (`open: true` leaves out resolved ones)
#   export {entry, target}             pdf or pptx: writes build/<target>/deck.<target>
#                                      and its ljos-deck.json, needs fs and run;
#                                      answers {out (from DIR), path (absolute),
#                                      slides, bytes}, as Studio does
import json
import os
import sys


def log(entry):
    path = os.environ.get("FAKE_STUDIO_LOG")
    if path:
        with open(path, "a") as out:
            out.write(json.dumps(entry) + "\n")


def parse(argv):
    caps, ljos, mcp, rest = "inspect", None, False, []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--mcp":
            mcp = True
        elif arg == "--caps":
            i += 1
            caps = argv[i]
        elif arg == "--ljos":
            i += 1
            ljos = argv[i]
        else:
            rest.append(arg)
        i += 1
    return mcp, set(caps.split(",")), ljos, (rest[-1] if rest else os.getcwd())


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def ok(value):
    return {"content": [{"type": "text", "text": json.dumps(value)}], "structuredContent": value}


def refused(text):
    return {"content": [{"type": "text", "text": text}], "isError": True}


def documents(root):
    found = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if not d.startswith(".") and d != "build"]
        for name in filenames:
            if name.endswith(".qml") or name.endswith(".ljos"):
                found.append(os.path.relpath(os.path.join(dirpath, name), root))
    return sorted(found)


def review(root, arguments, caps):
    if "inspect" not in caps:
        return refused("review needs the inspect capability")
    if arguments.get("action") != "list":
        return refused("the fake only lists")
    try:
        with open(os.path.join(root, ".studio", "review.json")) as source:
            comments = json.load(source).get("comments", [])
    except FileNotFoundError:
        comments = []
    if arguments.get("open"):
        comments = [c for c in comments if not c.get("resolved")]
    return ok({"comments": comments})


def export(root, arguments, caps):
    if not {"fs", "run"} <= caps:
        return refused("export needs the fs and run capabilities")
    target, entry = arguments.get("target"), arguments.get("entry")
    if target not in ("pdf", "pptx"):
        return refused("the fake exports decks only")
    if not os.path.isfile(os.path.join(root, entry or "")):
        return refused(f"no document {entry}")
    out = os.path.join("build", target)
    os.makedirs(os.path.join(root, out), exist_ok=True)
    deck = os.path.join(out, f"deck.{target}")
    body = b"%PDF-1.7 fake deck\n" if target == "pdf" else b"PK fake deck\n"
    with open(os.path.join(root, deck), "wb") as file:
        file.write(body)
    slides = [{"screen": "Title", "state": None}, {"screen": "Agenda", "state": None}]
    manifest = {
        "format": "ljos-deck",
        "target": target,
        "entry": entry,
        "files": [{"path": f"deck.{target}", "bytes": len(body)}],
        "slides": slides,
    }
    with open(os.path.join(root, out, "ljos-deck.json"), "w") as file:
        json.dump(manifest, file)
    return ok({"out": out, "path": os.path.join(root, out), "slides": len(slides), "bytes": len(body)})


def main():
    mcp, caps, ljos, root = parse(sys.argv[1:])
    log({"argv": sys.argv[1:], "cwd": os.getcwd()})
    if not mcp:
        return
    for line in sys.stdin:
        if not line.strip():
            continue
        message = json.loads(line)
        method, id = message.get("method"), message.get("id")
        if id is None:
            continue
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": id, "result": {
                "protocolVersion": message["params"]["protocolVersion"],
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "studio", "version": "0.0.0-fake"},
            }})
        elif method == "tools/call":
            name = message["params"]["name"]
            arguments = message["params"].get("arguments") or {}
            if name == "project_open":
                result = ok({"project": root, "documents": documents(root)})
            elif name == "review":
                result = review(root, arguments, caps)
            elif name == "export":
                result = export(root, arguments, caps)
            else:
                result = refused(f"the fake has no tool {name}")
            send({"jsonrpc": "2.0", "id": id, "result": result})
        else:
            send({"jsonrpc": "2.0", "id": id, "error": {"code": -32601, "message": method}})


main()
