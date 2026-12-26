# A fake agent's real call of a HAL-C2 tool, over the server the MC gave the agent. A prompt
# that says "HAL-C2 waits for THREAD into FILE" calls `hal_c2_thread_wait` on THREAD while
# its turn goes on, and writes what the agent heard to FILE, whole: {"answer": the JSON-RPC
# answer} or {"failed": why the request failed}.
import json, os, re, threading, urllib.request

ASK = re.compile(r"HAL-C2 waits for (\S+) into (\S+)")


def asked(text):
    """The call `text` asks for: ({"name", "arguments"}, the file), or None."""
    ask = ASK.search(text or "")
    if ask is None:
        return None
    return {"name": "hal_c2_thread_wait", "arguments": {"threadId": ask.group(1)}}, ask.group(2)


def heard(path, outcome):
    with open(path + ".part", "w") as f:
        json.dump(outcome, f)
    os.replace(path + ".part", path)


def begin(text, url, authorization):
    """Makes the call `text` asks for, if any, on a thread of its own."""
    call = asked(text)
    if call is None:
        return
    params, path = call

    def run():
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params})
        request = urllib.request.Request(url, data=body.encode(), headers={
            "Content-Type": "application/json", "Accept": "application/json",
            "Authorization": authorization})
        try:
            with urllib.request.urlopen(request) as answer:
                heard(path, {"answer": json.loads(answer.read())})
        except Exception as error:  # a refused, cut off or unreadable answer
            heard(path, {"failed": repr(error)})

    threading.Thread(target=run, daemon=True).start()


def begin_acp(text):
    """`begin`, from an ACP agent's environment, where the MC names its server however the
    session is given it."""
    if asked(text):
        begin(text, os.environ["HAL_C2_ACP_MCP_ENDPOINT"],
              os.environ["HAL_C2_ACP_MCP_AUTHORIZATION"])
