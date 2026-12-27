# Fake JSON-RPC peer for tests. Echoes requests; "ask" round-trips a server->client
# request first; "notify_me" emits a notification before replying; "stdout" writes
# params["raw"] to stdout as it is before replying; "stderr" writes
# params["lines"] to stderr before replying; the "exit" notification writes params["said"]
# to stderr and exits with params["code"]; the "die" request does the same, but closes its
# stdin and answers first, exiting a moment later, as a dying program does: what is
# written to it meanwhile fails. "print" writes as "stdout" does, without an answer; "hold"
# is never answered; "id" answers with the id it came with.
import json, os, sys, time

def send(msg):
    sys.stdout.write(json.dumps(msg) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    msg = json.loads(line)
    if "method" not in msg:
        continue
    method, params = msg["method"], msg.get("params")
    if method == "die":
        os.close(0)
        send({"id": msg["id"], "result": None})
        time.sleep(0.05)
    if method in ("exit", "die"):
        sys.stderr.write(params["said"] + "\n")
        sys.stderr.flush()
        sys.exit(params["code"])
    if method == "print":
        sys.stdout.write(params["raw"])
        sys.stdout.flush()
    if "id" not in msg or method in ("hold", "print"):
        continue
    if method == "id":
        send({"id": msg["id"], "result": {"id": msg["id"]}})
        continue
    if method == "notify_me":
        send({"method": "progress", "params": params})
    if method == "stdout":
        sys.stdout.write(params["raw"])
        sys.stdout.flush()
    if method == "stderr":
        sys.stderr.write("".join(l + "\n" for l in params["lines"]))
        sys.stderr.flush()
    if method == "ask":
        send({"id": "srv-1", "method": "approve", "params": params})
        answer = json.loads(sys.stdin.readline())
        send({"id": msg["id"], "result": {"answer": answer.get("result")}})
        continue
    send({"id": msg["id"], "result": {"method": method, "params": params}})
