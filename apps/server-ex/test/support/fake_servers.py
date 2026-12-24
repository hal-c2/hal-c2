# Servers a fake agent or a terminal starts, for the scenarios of who started what listens.
#
# Imported by the fake agents: `run(text)` does what a message asks for. "start a server:
# COMMAND" has a shell of its own session run COMMAND in the background and end, as an
# agent's shell tool does, so nothing that started it is left above it. "listen on port N
# yourself" makes the agent's own process a listener.
#
# Run as a program it is the server: fake_servers.py CONTROL [--html] [--port N]
# [--stubborn] [--worker]. It listens on localhost, on a free port unless one is given, and
# reports to the test's own listener on port CONTROL, one JSON line for each thing that
# happens: "started" with its pid, its port and whether it is the worker, "connection",
# "data" with the bytes in hex, and "term" for a SIGTERM, which a --stubborn one survives.
# --worker adds a second process on the same port, which reports over a connection of its
# own and is never stubborn. --html answers with a page. It ends when the test closes the
# connection or goes away.
import json, os, re, signal, socket, subprocess, sys, threading

own = []


def run(text):
    said = re.search(r"start a server: (.+)", text)
    if said:
        subprocess.run(["sh", "-c", said.group(1) + " &"], stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                       start_new_session=True, check=True)
    said = re.search(r"listen on port (\d+) yourself", text)
    if said:
        own.append(listener(int(said.group(1))))


def listener(port):
    listening = socket.socket()
    listening.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listening.bind(("127.0.0.1", port))
    listening.listen(16)
    return listening


PAGE = b"<!doctype html><title>dev</title>"


def serve(control, html=False, port=0, stubborn=False, worker=False):
    listening = listener(port)
    forked = worker and os.fork() == 0
    stubborn = stubborn and not forked
    test = socket.create_connection(("127.0.0.1", control))

    def say(event, **more):
        test.sendall((json.dumps({"event": event, **more}) + "\n").encode())

    def term(_signal, _frame):
        say("term")
        if not stubborn:
            os._exit(0)

    def leave_with_test():
        try:
            while test.recv(1):
                pass
        finally:
            os._exit(0)

    signal.signal(signal.SIGTERM, term)
    threading.Thread(target=leave_with_test, daemon=True).start()
    say("started", pid=os.getpid(), port=listening.getsockname()[1], worker=forked)
    while True:
        peer, _ = listening.accept()
        say("connection")
        peer.settimeout(2)
        try:
            data = peer.recv(65536)
            if data:
                say("data", hex=data.hex())
            if html and data:
                head = f"HTTP/1.1 200 OK\r\ncontent-type: text/html\r\ncontent-length: {len(PAGE)}\r\n\r\n"
                peer.sendall(head.encode() + PAGE)
        except OSError:
            pass
        peer.close()


if __name__ == "__main__":
    args = sys.argv[2:]
    serve(int(sys.argv[1]), html="--html" in args, stubborn="--stubborn" in args, worker="--worker" in args,
          port=int(args[args.index("--port") + 1]) if "--port" in args else 0)
