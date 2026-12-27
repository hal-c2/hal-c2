#!/usr/bin/env python3
# Fake `gh` for tests. Answers from the rules in $FAKE_GH_RULES, a JSON list of
# {"args": [substrings], "stdin": [substrings], "stdout": text | json, "stderr", "exit",
#  "sleep": seconds to wait before answering}:
# the first rule whose substrings all appear in the joined argv (and stdin) wins.
# A rule with "cmd" only answers when the fake runs under that name (it can be
# symlinked as glab, tea, az, ... so one rules file serves every host CLI).
# A rule with "cwd" (a folder) only answers a call made in it.
# A rule with "run" (a /bin/sh script) runs it in the call's cwd first, for commands
# such as `gh pr checkout` whose effect is on the checkout.
# A rule with "since" answering a GraphQL issue listing keeps only the issues whose
# "updatedAt" is at or after the listing's `filter.since`, as GitHub's `filterBy` does.
# A rule with "summaries" ({"owner/name#number": pullRequest node}, and "viewer", a
# login) answers a batched GraphQL summary read alias by alias, whichever pull requests
# it asks for and in whatever order; one it does not know is null. A pull request node
# with "commentsUnreadable" is answered without its comments, and with the error
# GitHub gives for a field it could not resolve at that alias's comments. One with
# "accessRefused" is answered null, with the FORBIDDEN error GitHub gives a token or
# an organization's SAML enforcement that refuses it. One with "unresolved" is answered
# with no repository, and the NOT_FOUND error GitHub gives for one the account cannot see.
# A rule with "bodies" (the same {"owner/name#number": pullRequest node}) answers a
# GraphQL `nodes(ids:)` read of comments and reviews with the "body" of the
# comment and review nodes whose "id" it asks for, in order; one it does not know is null.
# A rule with "pulls" (pull requests as `gh pr list --json` gives them) answers the
# MC's GraphQL pull request listing, a search or a repository's own list, a page of
# `first` after `after` at a time, with each pull request's checks summed up the way
# GitHub's `statusCheckRollup.state` does.
# A rule with "repository" ("owner/name") only answers a pull request listing of it.
# A rule with "record" (a path) appends the call's stdin to it once answered with exit 0,
# so a post a caller called off before it was answered is not recorded.
# A rule with "reviews" ({"path", "match", "login"}) answers `gh pr view --json` with its
# "stdout" whose "reviews" are the bodies recorded at "path" by calls whose argv had
# "match", each under "login": what GitHub has of the reviews posted to a pull request.
# A rule with "head" ({"status": "HTTP/2.0 403 Forbidden", "headers": {name: value}})
# answers nothing: the first one whose substrings match puts its status line and
# headers ahead of the answer of a call made with --include, as `gh api --include`
# does. A gh call with --include that no head rule matches gets "HTTP/2.0 200 OK" or,
# when it fails, "HTTP/2.0 500 Internal Server Error", with no headers. (tea prints
# its head to stderr, which its rules give themselves.)
# A rule with "out_file" (a path) copies that file to the call's --out-file, as
# `az devops invoke` writes a binary answer there.
# Every call is appended to $FAKE_GH_LOG as a JSON line {"cmd", "args", "stdin", "cwd"};
# a call's --in-file is its stdin, there and for matching.
import json, os, re, shutil, subprocess, sys, time
from datetime import datetime


def since(out, stdin):
    after = json.loads(stdin).get("variables", {}).get("filter", {}).get("since")
    if not after:
        return out
    issues = out["data"]["repository"]["issues"]
    nodes = [n for n in issues["nodes"] if datetime.fromisoformat(n["updatedAt"]) >= datetime.fromisoformat(after)]
    return {"data": {"repository": {"issues": {**issues, "nodes": nodes}}}}

def summaries(rule, stdin):
    query = json.loads(stdin).get("query", "")
    data = {"viewer": {"login": rule.get("viewer", "monalisa")}}
    errors = []
    for alias, owner, name, number in re.findall(
        r'(s\d+): repository\(owner: "([^"]+)", name: "([^"]+)"\) \{ pullRequest\(number: (\d+)\)', query
    ):
        pr = rule["summaries"].get(f"{owner}/{name}#{number}")
        if pr and pr.get("accessRefused"):
            pr = None
            errors.append({"type": "FORBIDDEN", "path": [alias, "pullRequest"],
                           "message": "Resource not accessible by integration"})
        if pr and pr.get("unresolved"):
            data[alias] = None
            errors.append({"type": "NOT_FOUND", "path": [alias],
                           "message": f"Could not resolve to a Repository with the name '{owner}/{name}'."})
            continue
        if pr and pr.get("commentsUnreadable"):
            pr = {**pr, "comments": None}
            del pr["commentsUnreadable"]
            errors.append({"type": "INTERNAL", "path": [alias, "pullRequest", "comments"],
                           "message": "Something went wrong while executing your query."})
        data[alias] = {"pullRequest": pr}
    body = {"data": data}
    errors += rule.get("errors", [])
    if errors:
        body["errors"] = errors
    return body

def bodies(rule, stdin):
    found = {}
    for pr in rule["bodies"].values():
        for node in ((pr or {}).get("comments") or {}).get("nodes", []) + ((pr or {}).get("reviews") or {}).get("nodes", []):
            if node.get("id"):
                found[node["id"]] = {"id": node["id"], "body": node.get("body", "")}
    ids = json.loads(stdin).get("variables", {}).get("ids", [])
    return {"data": {"nodes": [found.get(i) for i in ids]}}

FAILED = {"FAILURE", "ERROR", "TIMED_OUT", "CANCELLED", "STARTUP_FAILURE", "ACTION_REQUIRED"}

def rollup(contexts):
    if not contexts:
        return None
    if any((c.get("conclusion") or c.get("state") or "").upper() in FAILED for c in contexts):
        return {"state": "FAILURE"}
    if any((c.get("status") or "COMPLETED").upper() != "COMPLETED"
           or (c.get("state") or "").upper() in ("PENDING", "EXPECTED") for c in contexts):
        return {"state": "PENDING"}
    return {"state": "SUCCESS"}

def pull_node(pr):
    node = {k: v for k, v in pr.items() if k not in ("reviewRequests", "latestReviews", "labels", "statusCheckRollup")}
    node["reviewRequests"] = {"nodes": [{"requestedReviewer": r} for r in pr.get("reviewRequests") or []]}
    node["latestReviews"] = {"nodes": pr.get("latestReviews") or []}
    node["labels"] = {"nodes": pr.get("labels") or []}
    node["commits"] = {"nodes": [{"commit": {"statusCheckRollup": rollup(pr.get("statusCheckRollup"))}}]}
    return node

def pulls(prs, stdin):
    request = json.loads(stdin)
    variables = request.get("variables", {})
    start = int(variables.get("after") or 0)
    end = start + variables.get("first", 1)
    connection = {
        "pageInfo": {"hasNextPage": end < len(prs), "endCursor": str(end)},
        "nodes": [pull_node(pr) for pr in prs[start:end]],
    }
    if "search(" in request["query"]:
        return {"data": {"search": {**connection, "issueCount": len(prs)}}}
    return {"data": {"repository": {"pullRequests": connection}}}

def lists(repository, stdin):
    if "PullRequestList" not in stdin:
        return False
    variables = json.loads(stdin).get("variables", {})
    owner, name = repository.split("/", 1)
    return ("repo:" + repository + " ") in variables.get("q", "") or (
        variables.get("owner") == owner and variables.get("name") == name)

def reviews(out, spec):
    try:
        with open(spec["path"]) as f:
            lines = [json.loads(line) for line in f if line.strip()]
    except FileNotFoundError:
        lines = []
    posted = [
        {"id": "PRR_%d" % i, "author": {"login": spec["login"]}, "state": "COMMENTED",
         "body": json.loads(line["stdin"]).get("body", ""), "submittedAt": "2026-09-04T00:00:00Z"}
        for i, line in enumerate(lines) if spec["match"] in line["args"]
    ]
    return {**out, "reviews": out.get("reviews", []) + posted}

cmd = os.path.basename(sys.argv[0])
args = sys.argv[1:]
stdin = sys.stdin.read() if "-" in args else ""
if "--in-file" in args:
    with open(args[args.index("--in-file") + 1]) as f:
        stdin = f.read()
# A body handed over in a file is gone once the caller is done: log what it held.
body_file = None
if "--body-file" in args and args[args.index("--body-file") + 1] != "-":
    path = args[args.index("--body-file") + 1]
    with open(path) as f:
        body_file = {"path": path, "mode": oct(os.stat(path).st_mode & 0o777), "text": f.read()}
# One write per line on an appending descriptor, so calls running at once never interleave
# their lines: a buffered file splits a long line into several writes.
log = os.open(os.environ["FAKE_GH_LOG"], os.O_WRONLY | os.O_APPEND | os.O_CREAT)
os.write(log, (json.dumps({"cmd": cmd, "args": args, "stdin": stdin, "cwd": os.getcwd(),
                           "bodyFile": body_file,
                           "gitlabHost": os.environ.get("GITLAB_HOST"),
                           "gitlabTokenSet": bool(os.environ.get("GITLAB_TOKEN")),
                           "ghHost": os.environ.get("GH_HOST"),
                           "ghToken": os.environ.get("GH_TOKEN"),
                           "ghEnterpriseToken": os.environ.get("GH_ENTERPRISE_TOKEN")}) + "\n").encode())
os.close(log)

joined = " ".join(args)
with open(os.environ["FAKE_GH_RULES"]) as f:
    rules = json.load(f)

def matches(rule):
    return rule.get("cmd", cmd) == cmd and all(s in joined for s in rule.get("args", [])) and all(s in stdin for s in rule.get("stdin", [])) and ("repository" not in rule or lists(rule["repository"], stdin)) and ("cwd" not in rule or os.path.realpath(rule["cwd"]) == os.path.realpath(os.getcwd()))

head = next((r["head"] for r in rules if "head" in r and matches(r)), None)

def write_head(exit_code):
    if "--include" not in args or (head is None and cmd != "gh"):
        return
    h = head or {"status": "HTTP/2.0 200 OK" if exit_code == 0 else "HTTP/2.0 500 Internal Server Error"}
    sys.stdout.write(h["status"] + "\r\n" + "".join("%s: %s\r\n" % kv for kv in h.get("headers", {}).items()) + "\r\n")

for rule in rules:
    if "head" not in rule and matches(rule):
        if "run" in rule:
            subprocess.run(["/bin/sh", "-c", rule["run"]], check=True, stdout=sys.stderr)
        if "out_file" in rule and rule.get("exit", 0) == 0:
            shutil.copyfile(rule["out_file"], args[args.index("--out-file") + 1])
        time.sleep(rule.get("sleep", 0))
        out = rule.get("stdout", "")
        if rule.get("since"):
            out = since(out, stdin)
        if "summaries" in rule:
            out = summaries(rule, stdin)
        if "bodies" in rule:
            out = bodies(rule, stdin)
        if "reviews" in rule:
            out = reviews(out, rule["reviews"])
        if "pulls" in rule:
            out = pulls(rule["pulls"], stdin)
        try:
            write_head(rule.get("exit", 0))
            sys.stdout.write(out if isinstance(out, str) else json.dumps(out))
            sys.stderr.write(rule.get("stderr", ""))
            sys.stdout.flush()
        except BrokenPipeError:
            os._exit(1)  # the caller stopped waiting (a sleeping rule)
        if "record" in rule and rule.get("exit", 0) == 0:
            with open(rule["record"], "a") as f:
                f.write(json.dumps({"args": joined, "stdin": stdin}) + "\n")
        sys.exit(rule.get("exit", 0))

sys.stderr.write("fake " + cmd + ": no rule for " + joined + "\n")
sys.exit(1)
