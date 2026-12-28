#!/usr/bin/env python3
"""A stand-in for the `tailscale` CLI: `status --json`, `serve status --json`,
`serve --bg --https=N TARGET` and `serve --https=N off`, over a JSON state file
named by FAKE_TAILSCALE_STATE:

    {"self": {"DNSName": "box.tail.ts.net.", "TailscaleIPs": [...]},
     "peers": {"key": {"Online": true, "TailscaleIPs": [...]}},
     "serve": {"box.tail.ts.net:443": "http://127.0.0.1:3780"},
     "tun": false, "summary_bytes": 0, "serve_hangs": false, "loopback_only": false}

`tun` is what `status --json` says of the daemon's own network interface, which it leaves
out without one here. `summary_bytes` more are written to standard output by a `serve` that
worked; with `serve_hangs` it makes the mapping and never ends. With `loopback_only` it
refuses any other target, as the macOS apps do. Each call's arguments are a line of
`<state file>.calls`.
"""
import json, os, signal, sys

path = os.environ["FAKE_TAILSCALE_STATE"]
with open(path) as f:
    state = json.load(f)
args = sys.argv[1:]
with open(path + ".calls", "a") as f:
    f.write(" ".join(args) + "\n")
name = state["self"].get("DNSName", "").rstrip(".")

if args == ["status", "--json"]:
    status = {"BackendState": "Running", "Self": state["self"], "Peer": state.get("peers", {})}
    if "tun" in state:
        status["TUN"] = state["tun"]
    print(json.dumps(status))
elif args == ["serve", "status", "--json"]:
    web = {host: {"Handlers": {"/": {"Proxy": target}}} for host, target in state.get("serve", {}).items()}
    print(json.dumps({"Web": web} if web else {}))
elif args[:1] == ["serve"]:
    port = next(a.split("=", 1)[1] for a in args if a.startswith("--https="))
    rest = [a for a in args[1:] if not a.startswith("--")]
    if rest != ["off"] and state.get("loopback_only") and "//127.0.0.1:" not in rest[0]:
        sys.stderr.write(
            "Warning: the MacOS extension doesn't support connecting to remote destinations from non-default route\n"
        )
        sys.exit(1)
    serve = state.setdefault("serve", {})
    if rest == ["off"]:
        serve.pop(f"{name}:{port}", None)
    else:
        serve[f"{name}:{port}"] = rest[0]
        print(f"Available within your tailnet:\n\nhttps://{name}:{port}/\n|-- proxy {rest[0]}")
        print("." * state.get("summary_bytes", 0))
    with open(path, "w") as f:
        json.dump(state, f)
    if rest != ["off"] and state.get("serve_hangs"):
        signal.pause()
else:
    sys.stderr.write(f"fake tailscale: unsupported {args}\n")
    sys.exit(2)
