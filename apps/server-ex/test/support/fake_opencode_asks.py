# The permission asks of the HTTP API that OpenCode 1's `opencode acp --port` serves, for
# the fakes that stand in for it. As in OpenCode 1.19:
#   GET /session/:id                  the session, with the `directory` it runs in
#   GET /event                        the events of a folder (server-sent, chunked),
#                                     `server.connected` first, then each ask as
#                                     `permission.asked` and its answer as `permission.replied`
#   GET /permission                   the asks still waiting there
#   POST /permission/:id/reply        {reply, message}; a rejected ask takes the other
#                                     waiting asks of its session with it, and an ask that is
#                                     not waiting (any more) is a 404
# The folder is the `x-opencode-directory` header's, else the one the program runs in.
# The asks of the thread's own session and of its subagents' are all there: only an ask's
# `sessionID` tells them apart.
import base64, itertools, json, os, queue, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlsplit


class Asks:
    """`folder(session)` names the folder a session runs in, `replied(ask, reply, message)`
    hears each answer over HTTP, once an ask, and `fails(endpoint)` (event, session, list or
    reply) may name an HTTP status to fail a request with."""

    def __init__(self, folder, replied=lambda *_: None, fails=lambda _: None):
        self.folder, self.replied, self.fails = folder, replied, fails
        self.lock = threading.RLock()
        self.waiting = {}  # id -> ask
        self.streams = {}  # queue -> folder
        self.ids = itertools.count(1)

    def publish(self, folder, kind, properties):
        for stream, at in self.streams.items():
            if at == folder:
                stream.put({"id": "evt", "type": kind, "properties": properties})

    def ask(self, session, permission, patterns, missed=False):
        """An ask of `session`, and its id. A `missed` one is asked just after every event
        stream ended, so none of them carries it."""
        with self.lock:
            if missed:
                self.hang_up()
            ask = {"id": "per_%d_%d" % (os.getpid(), next(self.ids)), "sessionID": session,
                   "permission": permission, "patterns": patterns, "metadata": {},
                   "always": patterns}
            self.waiting[ask["id"]] = ask
            self.publish(self.folder(session), "permission.asked", ask)
            return ask["id"]

    def hang_up(self):
        with self.lock:
            for stream in self.streams:
                stream.put(None)
            self.streams = {}

    def settle(self, id, reply, message=None):
        """Answers the ask `id`; the asks that ends, none for one that is not waiting."""
        with self.lock:
            ask = self.waiting.get(id)
            ended = [] if ask is None else [ask] if reply != "reject" else [ask] + [
                a for a in self.waiting.values() if a["sessionID"] == ask["sessionID"] and a is not ask]
            for a in ended:
                del self.waiting[a["id"]]
                self.publish(self.folder(a["sessionID"]), "permission.replied",
                             {"sessionID": a["sessionID"], "requestID": a["id"], "reply": reply})
            return ended

    def handle(self, http, method):
        """Answers `http`'s request (a BaseHTTPRequestHandler) if it is one of these."""
        parts = urlsplit(http.path).path.strip("/").split("/")
        folder = unquote(http.headers.get("x-opencode-directory") or os.getcwd())
        routes = {("GET", "event", 1): "event", ("GET", "session", 2): "session",
                  ("GET", "permission", 1): "list", ("POST", "permission", 3): "reply"}
        endpoint = routes.get((method, parts[0], len(parts)))
        if endpoint is None:
            return False
        length = int(http.headers.get("content-length") or 0)
        body = json.loads(http.rfile.read(length)) if length else {}
        password = os.environ.get("OPENCODE_SERVER_PASSWORD", "")
        wanted = "Basic " + base64.b64encode(("opencode:" + password).encode()).decode()
        status = 401 if http.headers.get("authorization") != wanted else self.fails(endpoint)
        if status:
            answer(http, status, {"message": "the fake fails this"})
        elif endpoint == "event":
            self.stream(http, folder)
        elif endpoint == "session":
            answer(http, 200, {"id": parts[1], "directory": self.folder(parts[1])})
        elif endpoint == "list":
            with self.lock:
                asks = [a for a in self.waiting.values() if self.folder(a["sessionID"]) == folder]
            answer(http, 200, asks)
        else:
            with self.lock:
                ask = self.waiting.get(parts[1])
                here = ask is not None and self.folder(ask["sessionID"]) == folder
                ended = self.settle(parts[1], body.get("reply"), body.get("message")) if here else []
            # Answered before the turn goes on, which may end this process.
            answer(http, 200 if ended else 404,
                   True if ended else {"message": "Permission request not found"})
            for a in ended:
                self.replied(a, body.get("reply"), body.get("message") if a is ask else None)
        return True

    def stream(self, http, folder):
        events = queue.Queue()
        events.put({"id": "evt", "type": "server.connected", "properties": {}})
        with self.lock:
            self.streams[events] = folder
        http.protocol_version = "HTTP/1.1"
        http.close_connection = True
        http.send_response(200)
        http.send_header("content-type", "text/event-stream")
        http.send_header("transfer-encoding", "chunked")
        http.end_headers()
        try:
            while True:
                event = events.get()
                data = b"" if event is None else b"event: message\ndata: %s\n\n" % json.dumps(event).encode()
                http.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
                http.wfile.flush()
                if event is None:
                    return
        except OSError:
            pass
        finally:
            with self.lock:
                self.streams.pop(events, None)


def answer(http, status, body):
    data = json.dumps(body).encode()
    http.send_response(status)
    http.send_header("content-type", "application/json")
    http.send_header("content-length", str(len(data)))
    http.end_headers()
    http.wfile.write(data)


def serve(asks, port):
    """Serves `asks`, and nothing else, on 127.0.0.1:`port`."""
    class Api(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def any(self):
            if not asks.handle(self, self.command):
                answer(self, 404, {"message": "not found"})

        do_GET = do_POST = do_PATCH = do_DELETE = any

    server = ThreadingHTTPServer(("127.0.0.1", port), Api)
    threading.Thread(target=server.serve_forever, daemon=True).start()


def port():
    """The port of `--port`, or None."""
    args = sys.argv[1:]
    return int(args[args.index("--port") + 1]) if "--port" in args else None
