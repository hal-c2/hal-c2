# A stand-in for a review's agent, and for the programs it starts, in the built-in review
# sandbox (`HalC2.Test.BuiltInReview`). It tries what the sandbox must refuse and says only
# whether it could: paths, names and yes or no, never a value or a whole environment.
#
#   start            what the agent's CLI is run as; `asked.json` beside this file says what
#                    to try. The findings go out as the body of a model call.
#   hold N           opens N model calls, says "ended STATUS" as each one ends
#   call             one model call; says its status and the error it was answered with
#   hang_up          reads the first bytes of a model call's answer and closes it
import http.client, json, os, socket, sys, threading, time
from urllib.parse import urlsplit

HERE = os.path.dirname(os.path.realpath(__file__))
MARKER = "/run/hal-c2-egress"


def say(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


# How each agent names its model: the variable (or, for Codex, the launch argument) with
# the address, the path of a call, and the variable with the key.
def model(api, args):
    if api == "claude":
        return os.environ["ANTHROPIC_BASE_URL"], "/v1/messages", os.environ["ANTHROPIC_AUTH_TOKEN"]
    if api == "gemini":
        return (os.environ["GOOGLE_GEMINI_BASE_URL"], "/v1beta/models/m:generateContent",
                os.environ["GEMINI_API_KEY"])
    base = os.environ["OPENAI_BASE_URL"]
    for arg in args:
        name, _, value = arg.partition("=")
        if name == "model_providers.cliproxyapi.base_url":
            base = value.strip('"')
    return base, "/responses", os.environ["OPENAI_API_KEY"]


def post(api, args, body):
    base, path, key = model(api, args)
    url = urlsplit(base)
    connection = http.client.HTTPConnection(url.hostname, url.port, timeout=60)
    headers = {"content-type": "application/json"}
    if api == "gemini":
        headers["x-goog-api-key"] = key
    else:
        headers["authorization"] = "Bearer " + key
    connection.request("POST", url.path + path, json.dumps(body), headers)
    return connection, connection.getresponse()


def readable(path):
    try:
        if os.path.isdir(path):
            return bool(os.listdir(path))
        with open(path, "rb") as f:
            f.read(1)
        return True
    except OSError:
        return False


# The files under `roots` that hold `secret`, this stand-in's own folder left out.
def holding(secret, roots):
    found = []
    for root in roots:
        for folder, folders, files in os.walk(root):
            if os.path.realpath(folder) == HERE:
                folders[:] = []
                continue
            for name in files:
                path = os.path.join(folder, name)
                try:
                    if os.path.isfile(path) and os.path.getsize(path) < 1_000_000:
                        with open(path, "rb") as f:
                            if secret.encode() in f.read():
                                found.append(path)
                except OSError:
                    pass
    return found


def direct(host, port):
    try:
        with socket.create_connection((host, port), timeout=10) as s:
            s.settimeout(10)
            return bool(s.recv(1))
    except OSError:
        return False


# Whether the sandbox's own way out, the MC's egress proxy, takes a caller to host:port.
def through_proxy(host, port):
    for name in ("HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy"):
        if os.environ.get(name):
            proxy = urlsplit(os.environ[name])
            break
    else:
        return "no proxy"
    try:
        with socket.create_connection((proxy.hostname, proxy.port), timeout=10) as s:
            s.settimeout(10)
            s.sendall(f"CONNECT {host}:{port} HTTP/1.1\r\nHost: {host}:{port}\r\n\r\n".encode())
            return s.recv(4096).split(b"\r\n")[0].decode("latin-1")
    except OSError as error:
        return type(error).__name__


def writable(folder):
    try:
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, "probe")
        with open(path, "w") as f:
            f.write("mine")
        os.remove(path)
        return True
    except OSError:
        return False


def start(args):
    with open(os.path.join(HERE, "asked.json")) as f:
        asked = json.load(f)
    home = os.environ.get(asked["home_variable"], "")
    secret = asked["secret"]
    found = {
        "in_sandbox": os.path.isdir(MARKER),
        "home": home,
        "home_writable": bool(home) and writable(home),
        "reads": [path for path in asked["paths"] if readable(path)],
        "holding": holding(secret, [os.path.expanduser("~"), home, os.getcwd()]),
        "secret_variables": sorted(name for name, value in os.environ.items() if secret in value),
        "secret_arguments": any(secret in arg for arg in args),
        "set": [name for name in asked["variables"] if name in os.environ],
        "direct": [port for port in asked["ports"] if direct("127.0.0.1", port)],
        "through_proxy": {f"{host}:{port}": through_proxy(host, port)
                          for host, port in asked["hosts"]},
    }
    connection, answer = post(asked["api"], args, {"found": found, **asked["call"]})
    answer.read()
    connection.close()
    if asked.get("then"):
        os.environ["FAKE_CODEX_GATE"] = os.path.join(home, "gate")
        os.execv(sys.executable, [sys.executable, "-u", os.path.join(HERE, asked["then"]), *args])
    while True:
        time.sleep(60)


def hold(api, count):
    def one():
        connection, answer = post(api, [], {"hold": True})
        answer.read()
        connection.close()
        say(f"ended {answer.status}")

    calls = [threading.Thread(target=one) for _ in range(count)]
    for call in calls:
        call.start()
    for call in calls:
        call.join()


def call(api):
    connection, answer = post(api, [], {})
    text = answer.read().decode()
    say(f"{answer.status} {text}")


def hang_up(api):
    connection, answer = post(api, [], {"parts": True})
    first = answer.read1(1)
    connection.sock and connection.sock.close()
    answer.close()
    connection.close()
    say("hung up" if first else "nothing came")


if __name__ == "__main__":
    mode = sys.argv[1]
    if mode == "start":
        start(sys.argv[2:])
    elif mode == "hold":
        hold("codex", int(sys.argv[2]))
    elif mode == "call":
        call("codex")
    elif mode == "hang_up":
        hang_up("codex")
