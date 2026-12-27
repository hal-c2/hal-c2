#!/usr/bin/env python3
# Fake `claude -p` and `codex exec` for text generation tests. Appends each call
# (argv, cwd, prompt, pid) to $FAKE_TEXT_LOG and answers every key its JSON schema asks
# for with "<cli> <key>" (false for booleans). $FAKE_TEXT_ANSWER (a JSON object)
# replaces answers by key, and $FAKE_TEXT_ANSWER_WHEN (a JSON object of texts to such
# objects) once more for a prompt that holds the text.
# $FAKE_TEXT_FAIL makes the call fail with that message and
# $FAKE_TEXT_HANG makes it never answer. $FAKE_TEXT_EXIT makes it exit with that code
# (printing $FAKE_TEXT_FAIL, if any, on stderr), and $FAKE_TEXT_STDOUT replaces what
# Claude prints on stdout (before it exits). Claude's answer reports usage as Claude's does.
#
# With $FAKE_TEXT_ANSWERS set, a title comes from that file instead, one line per
# call, used up in order: "fail" fails the call, and an empty or missing file titles
# the thread with the first words of the message its prompt carries.
#
# $FAKE_TEXT_MUST_SAVE is a Claude (2.0.60 to 2.0.62) that does not know
# --no-session-persistence. With $FAKE_TEXT_SESSIONS a Claude call without that flag leaves
# its session in $CLAUDE_CONFIG_DIR/projects, as Claude Code does.
import errno, hashlib, json, os, re, sys, time, uuid

args = sys.argv[1:]


def launch_mcp_servers():
    # What the `mcp_servers` overrides on the command line leave, read as Codex reads them:
    # the key ends at the first "=" and splits at every dot, and a table replaces the ones
    # set before it. Returns each server's name and the settings it has.
    servers = {}
    for flag, value in zip(args, args[1:]):
        key, _, setting = value.partition("=")
        path = key.strip().split(".")
        if flag not in ("-c", "--config") or path[0] != "mcp_servers":
            continue
        if len(path) == 1:
            import tomllib  # only here: Python 3.11 and later have it

            servers = tomllib.loads("x = " + setting)["x"]
        else:
            servers.setdefault(path[1], {})[".".join(path[2:])] = setting
    return servers


# `codex ... mcp list --json`: the servers $FAKE_CODEX_MCP lists (a JSON array) and those
# the launch arguments define, or a failure with $FAKE_CODEX_MCP_FAIL. Logged apart from
# the writing calls.
if args[-3:] == ["mcp", "list", "--json"]:
    if os.environ.get("FAKE_TEXT_LOG"):
        with open(os.environ["FAKE_TEXT_LOG"] + ".mcp", "a") as f:
            f.write(json.dumps(args) + "\n")
    if "--strict-config" in args:
        sys.stderr.write("`--strict-config` is not supported for `codex mcp`\n")
        sys.exit(1)
    if os.environ.get("FAKE_CODEX_MCP_FAIL"):
        sys.stderr.write("cannot list\n")
        sys.exit(1)
    # A home with an mcp.json lists what it holds (a home of its own configuration).
    mcp = os.path.join(os.environ.get("CODEX_HOME") or "", "mcp.json")
    if os.environ.get("CODEX_HOME") and os.path.exists(mcp):
        with open(mcp, encoding="utf-8") as f:
            print(f.read())
        sys.exit(0)
    listed = json.loads(os.environ.get("FAKE_CODEX_MCP") or "[]")
    print(json.dumps(listed + [{"name": name, "enabled": True} for name in launch_mcp_servers()]))
    sys.exit(0)

unsaved = "--no-session-persistence"
if os.environ.get("FAKE_TEXT_MUST_SAVE") and unsaved in args:
    sys.stderr.write("error: unknown option '%s'\n" % unsaved)
    sys.exit(1)

# A commit subject or a patch may hold bytes that are not UTF-8.
prompt = sys.stdin.buffer.read().decode("utf-8", "replace")
codex = args[:1] == ["exec"]

if not codex and os.environ.get("FAKE_CLAUDE_MANAGED_MCP"):
    sys.dont_write_bytecode = True  # its own module leaves no __pycache__ in the tree
    import fake_managed_mcp

    fake_managed_mcp.start(os.environ["FAKE_CLAUDE_MANAGED_MCP"])

if not codex and os.environ.get("FAKE_TEXT_SESSIONS") and unsaved not in args:
    project = os.path.join(os.environ["CLAUDE_CONFIG_DIR"], "projects", re.sub(r"[^A-Za-z0-9]", "-", os.getcwd()))
    os.makedirs(project, exist_ok=True)
    with open(os.path.join(project, "%s.jsonl" % uuid.uuid4()), "w") as f:
        f.write(json.dumps({"type": "user", "cwd": os.getcwd(), "message": {"role": "user", "content": prompt}}) + "\n")



def codex_files():
    # config.toml is logged as is; auth.json only as its sha256, so a call that reaches the
    # login fallback without a seeded home never writes a real token into a log.
    home = os.environ.get("CODEX_HOME")
    files = {}
    modes = {}
    if home:
        path = os.path.join(home, "config.toml")
        if os.path.exists(path):
            with open(path, encoding="utf-8") as f:
                files["config.toml"] = f.read()
        path = os.path.join(home, "auth.json")
        if os.path.exists(path):
            with open(path, "rb") as f:
                files["auth.json"] = hashlib.sha256(f.read()).hexdigest()
            modes["auth.json"] = oct(os.stat(path).st_mode & 0o777)
        if os.path.isdir(home):
            modes["."] = oct(os.stat(home).st_mode & 0o777)
    return files, modes

log = os.environ.get("FAKE_TEXT_LOG")
if log:
    with open(log, "a") as f:
        f.write(json.dumps({"argv": args, "cwd": os.getcwd(), "prompt": prompt, "pid": os.getpid(),
                            "codexHome": os.environ.get("CODEX_HOME"),
                            "codexFiles": codex_files()[0], "codexModes": codex_files()[1],
                            "claudeConfigDir": os.environ.get("CLAUDE_CONFIG_DIR"),
                            "codexHome": os.environ.get("CODEX_HOME"),
                            "entrypoint": os.environ.get("CLAUDE_CODE_ENTRYPOINT"),
                            "claudecode": os.environ.get("CLAUDECODE")}) + "\n")

# $FAKE_TEXT_HOLD names a fifo the first call reads (and removes) before it answers, so
# a test holds the caller there until it writes to it; later calls neither hold nor
# write to $FAKE_TEXT_STARTED.
hold = os.environ.get("FAKE_TEXT_HOLD")
held = bool(hold) and os.path.exists(hold)

# $FAKE_TEXT_STARTED names a fifo the call writes to once logged: a receipt for a test
# that stops the caller while this call runs.
if os.environ.get("FAKE_TEXT_STARTED") and (held or not hold):
    # Non-blocking, retried briefly: a test that attached no reader fails on its own
    # assertion instead of hanging this process in open().
    for _ in range(50):
        try:
            fd = os.open(os.environ["FAKE_TEXT_STARTED"], os.O_WRONLY | os.O_NONBLOCK)
            os.write(fd, b"started")
            os.close(fd)
            break
        except OSError as e:
            if e.errno != errno.ENXIO:
                break
            time.sleep(0.1)

if held:
    with open(hold) as f:
        f.read()
    os.unlink(hold)

if codex:
    schema = json.load(open(args[args.index("--output-schema") + 1]))
else:
    schema = json.loads(args[args.index("--json-schema") + 1])

# With $FAKE_CODEX_MCP_CHECK (the names config.toml describes, a JSON array) `codex exec`
# refuses a server that only overrides name and none describes, as Codex does, and one
# still switched on.
if codex and os.environ.get("FAKE_CODEX_MCP_CHECK"):
    described = json.loads(os.environ["FAKE_CODEX_MCP_CHECK"])
    servers = launch_mcp_servers()
    for name, settings in servers.items():
        if name not in described and not {"command", "url"} & set(settings):
            sys.stderr.write("Error loading config.toml: invalid transport in `mcp_servers.%s`\n" % name)
            sys.exit(1)
    on = [name for name in set(described) | set(servers)
          if str(servers.get(name, {}).get("enabled")).lower() != "false"]
    if on:
        sys.stderr.write("MCP servers left on: %s\n" % ", ".join(sorted(on)))
        sys.exit(1)

if os.environ.get("FAKE_TEXT_HANG"):
    while True:
        time.sleep(60)

if os.environ.get("FAKE_TEXT_STDOUT") is not None and not codex:
    print(os.environ["FAKE_TEXT_STDOUT"])

if os.environ.get("FAKE_TEXT_FAIL") or os.environ.get("FAKE_TEXT_EXIT"):
    if os.environ.get("FAKE_TEXT_FAIL"):
        sys.stderr.write(os.environ["FAKE_TEXT_FAIL"] + "\n")
    sys.exit(int(os.environ.get("FAKE_TEXT_EXIT") or 1))

if os.environ.get("FAKE_TEXT_STDOUT") is not None and not codex:
    sys.exit(0)

name = "codex" if codex else "claude"
out = {key: (False if spec["type"] == "boolean" else "%s %s" % (name, key))
       for key, spec in schema["properties"].items()}
out.update(json.loads(os.environ.get("FAKE_TEXT_ANSWER") or "{}"))
for text, answer in json.loads(os.environ.get("FAKE_TEXT_ANSWER_WHEN") or "{}").items():
    if text in prompt:
        out.update(answer)

answers = os.environ.get("FAKE_TEXT_ANSWERS")
if answers and "title" in out:
    lines = open(answers).read().splitlines() if os.path.exists(answers) else []
    with open(answers, "w") as f:
        f.write("\n".join(lines[1:]))
    answer = lines[0] if lines else None
    if answer == "fail":
        sys.stderr.write("scripted failure\n")
        sys.exit(1)
    if answer is None:
        found = re.search(r"User message:\n(.+)", prompt) or re.search(r"USER:\n(.+)", prompt)
        answer = " ".join(found.group(1).split()[:6]) if found else "Untitled"
    out["title"] = answer

if codex:
    with open(args[args.index("--output-last-message") + 1], "w") as f:
        f.write(json.dumps(out))
else:
    # What Claude reports the call used: a token per four characters, half the prompt cached.
    usage = {"input_tokens": len(prompt) // 8, "cache_read_input_tokens": len(prompt) // 8,
             "output_tokens": len(json.dumps(out)) // 4}
    print(json.dumps([{"type": "system"},
                      {"type": "result", "structured_output": out, "usage": usage, "total_cost_usd": 0.0001}]))
