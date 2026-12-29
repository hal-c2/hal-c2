"""release-check.sh and main-check.sh keep one issue each: opened by a failure, added to by
the next, closed by a pass. `gh` and `git` are fakes, so nothing leaves this machine."""

import json
import os
import pathlib
import subprocess
import tempfile
import unittest

SCRIPTS = pathlib.Path(__file__).parent
WORKFLOW = SCRIPTS.parent / "workflows/release.yml"
SHA = "a" * 40

# Reads answer from $FAKE/reads.json, by path; every write is kept in $FAKE/writes.
GH = """#!/usr/bin/env python3
import json, os, pathlib, subprocess, sys
fake, args = pathlib.Path(os.environ["FAKE"]), sys.argv[1:]
reads = json.loads((fake / "reads.json").read_text())
if args[:2] == ["issue", "list"]:
    print(reads["issues"].get(args[args.index("--label") + 1], ""))
elif args[0] == "api" and not {"-f", "-X"} & set(args):
    path = next(a for a in args if a.startswith("repos/"))
    if path not in reads:
        print('{"message":"Not Found"}')
        sys.exit("gh: Not Found (HTTP 404)")
    if isinstance(reads[path], str):
        if "\\x1b" in reads[path] and "--allow-escape-sequences" not in args:
            sys.exit("the response contains terminal escape sequences")
        print(reads[path])
    else:
        sys.exit(subprocess.run(["jq", "-rc", args[args.index("--jq") + 1]],
                                input=json.dumps(reads[path]), text=True).returncode)
else:
    with open(fake / "writes", "a") as writes:
        writes.write(json.dumps(args) + "\\n")
"""
GIT = "#!/bin/sh\necho 'bbbbbbbbbb\trefs/heads/verified'\n"


def job(number, name, conclusion="failure", step="Build the MC"):
    steps = [{"name": "Checkout", "conclusion": "success"}, {"name": step, "conclusion": conclusion}]
    return {"id": number, "name": name, "html_url": f"https://job/{number}", "conclusion": conclusion, "steps": steps}


class CheckIssue(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.fake = pathlib.Path(scratch.name)
        for name, body in {"gh": GH, "git": GIT}.items():
            (self.fake / name).write_text(body)
            (self.fake / name).chmod(0o755)

    def run_script(self, script, *results, jobs=(), issues=None, api=None):
        """Runs it as the workflow does and returns its exit code and what it wrote."""
        reads = {f"repos/o/r/{path}": answer for path, answer in (api or {}).items()}
        reads["repos/o/r/actions/runs/7/attempts/2/jobs"] = {"jobs": list(jobs)}
        reads["issues"] = issues or {}
        (self.fake / "reads.json").write_text(json.dumps(reads))
        run = subprocess.run(
            [SCRIPTS / script, *results],
            env={
                "PATH": f"{self.fake}:{os.environ['PATH']}",
                "FAKE": str(self.fake),
                "GITHUB_REPOSITORY": "o/r",
                "GITHUB_SHA": SHA,
                "RUN_ID": "7",
                "RUN_ATTEMPT": "2",
            },
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=60,
        )
        writes = self.fake / "writes"
        written = [json.loads(line) for line in writes.read_text().splitlines()] if writes.exists() else []
        return run.returncode, [args for args in written if args[0] != "label"], run.stdout

    def test_a_failed_weekly_build_opens_an_issue_with_what_failed(self):
        log = "\ufeff2026-12-28T05:41:00.1Z early\r\n" + "".join(
            f"2026-12-28T05:42:00.1Z {line}\r\n"
            for line in [f"line {n}" for n in range(40)]
            + ["\x1b[31mError: not the pinned Node\x1b[0m", "##[error]Process completed with exit code 1.", "Post job cleanup."]
        )
        code, writes, out = self.run_script(
            "release-check.sh",
            "success",
            "failure",
            jobs=[
                job(1, "Preflight", "success"),
                job(2, "Build and smoke (linux-x64)"),
                job(3, "Build and smoke (windows-x64)", step="Setup mise"),
                job(4, "Build and smoke (darwin-arm64)", "cancelled"),
            ],
            api={
                "actions/jobs/2/logs": log,
                "check-runs/4/annotations": [
                    {"annotation_level": "failure", "message": "The job was not acquired by Runner"},
                    {"annotation_level": "notice", "message": "Longer queue times"},
                ],
            },
        )
        self.assertEqual(code, 0, out)
        [create] = writes
        self.assertEqual(create[:2], ["issue", "create"])
        self.assertEqual(create[create.index("--label") + 1], "release-check")
        body = create[create.index("--body") + 1]
        self.assertIn("[Build and smoke (linux-x64)](https://job/2): failure in “Build the MC”", body)
        self.assertIn("\nError: not the pinned Node\n##[error]Process completed with exit code 1.\n~~~", body)
        self.assertIn("[Build and smoke (darwin-arm64)](https://job/4): cancelled\n\n~~~~~~~~~~~~text\nThe job was not acquired by Runner\n~~~", body)
        self.assertIn("https://github.com/o/r/actions/runs/7", body)
        for absent in ("windows", "Preflight", "Post job", "early", "Not Found", "queue times", "\x1b"):
            self.assertNotIn(absent, body)

    def test_the_next_failed_week_adds_to_the_open_issue(self):
        code, writes, out = self.run_script(
            "release-check.sh", "failure", "skipped", jobs=[job(1, "Preflight", step="Gates")], issues={"release-check": 12}
        )
        self.assertEqual(code, 0, out)
        [comment] = writes
        self.assertEqual(comment[:3], ["issue", "comment", "12"])
        self.assertIn("[Preflight](https://job/1): failure in “Gates”", comment[-1])

    # A failed Windows row leaves the build job's result a success (continue-on-error).
    def test_a_passing_week_closes_the_open_issue_and_files_none(self):
        windows = [job(3, "Build and smoke (windows-x64)")]
        code, writes, out = self.run_script("release-check.sh", "success", "success", jobs=windows)
        self.assertEqual((code, writes), (0, []), out)
        code, writes, out = self.run_script(
            "release-check.sh", "success", "success", jobs=windows, issues={"release-check": 12, "main-check": 9}
        )
        self.assertEqual(code, 0, out)
        self.assertEqual([args[:3] for args in writes], [["issue", "close", "12"]])

    def test_the_workflow_names_its_build_jobs_as_the_report_reads_them(self):
        self.assertIn("name: Build and smoke (${{ matrix.id }})", WORKFLOW.read_text())

    def test_a_failed_main_check_names_its_jobs_and_the_commits_since_verified(self):
        compare = {f"compare/bbbbbbbbbb...{SHA}": {"commits": [{"sha": "c" * 40, "commit": {"message": "fix: x\n\nmore"}}]}}
        jobs = [job(1, "MC props"), job(2, "CI result"), job(3, "Phone", "timed_out"), job(4, "TUI", "success")]
        for issues, verb in ({}, ["issue", "create"]), ({"main-check": 9}, ["issue", "comment", "9"]):
            (self.fake / "writes").unlink(missing_ok=True)
            code, writes, out = self.run_script("main-check.sh", "failure", jobs=jobs, issues=issues, api=compare)
            self.assertEqual(code, 1, out)
            [write] = writes
            self.assertEqual(write[: len(verb)], verb)
            self.assertIn(
                "Failed jobs:\n- [MC props](https://job/1): failure\n- [Phone](https://job/3): timed_out\n\n", write[-1]
            )
            self.assertIn("- cccccccccc fix: x", write[-1])

    def test_a_passing_main_check_moves_verified_and_closes_its_issue(self):
        code, writes, out = self.run_script(
            "main-check.sh",
            "success",
            issues={"main-check": 9, "release-check": 12},
            api={f"compare/bbbbbbbbbb...{SHA}": {"status": "ahead"}},
        )
        self.assertEqual(code, 0, out)
        [move, close] = writes
        self.assertEqual(move[:4], ["api", "-X", "PATCH", "repos/o/r/git/refs/heads/verified"])
        self.assertEqual(close[:3], ["issue", "close", "9"])


if __name__ == "__main__":
    unittest.main()
