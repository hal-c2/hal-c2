"""ci-changes.sh runs every feature file in exactly one scenario job, a changed one's included,
and ci.yml's MC tests jobs run every chunk of the unit tests once."""

import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name("ci-changes.sh")
ROOT = SCRIPT.parents[2]
# The caller's git setup stays out of the repository made here.
ENV = {
    **{k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "CI_BASE"))},
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_CONFIG_SYSTEM": os.devnull,
}


def run(*command, cwd=ROOT):
    return subprocess.run(
        [str(part) for part in command], cwd=cwd, env=ENV, check=True, capture_output=True, text=True
    ).stdout


def groups(mode, script=SCRIPT, cwd=ROOT):
    out = dict(line.split("=", 1) for line in run(script, mode, cwd=cwd).splitlines())
    return json.loads(out["scenarios"])


class ScenarioGroups(unittest.TestCase):
    def test_every_feature_file_runs_in_exactly_one_group(self):
        ran = [f for group in groups("all") for f in run(SCRIPT, "files", group).splitlines()]
        tracked = run("git", "ls-files", "features/*.feature").splitlines()
        self.assertGreater(len(tracked), 0)
        self.assertEqual(sorted(ran), sorted(f.removeprefix("features/") for f in tracked))

    def test_every_feature_file_reaches_the_runner_under_its_own_name(self):
        # ci.yml joins the names with commas, and the runner reads each as a glob and
        # passes over one that matches nothing: another character could lose the file.
        tracked = run("git", "ls-files", "features/*.feature").splitlines()
        self.assertEqual([f for f in tracked if not re.fullmatch(r"[A-Za-z0-9._/-]+", f)], [])

    def test_a_group_no_file_is_in_fails(self):
        run_ = subprocess.run([SCRIPT, "files", "gone"], env=ENV, capture_output=True, text=True)
        self.assertEqual(run_.returncode, 1)
        self.assertIn("no feature file is in the group 'gone'", run_.stderr)

    def test_a_changed_feature_selects_the_group_that_runs_it(self):
        files = [
            "mc/orchestration/runs.feature",
            "mc/platform/service.feature",
            "providers/claude.feature",
            "providers/pi.feature",
            # Named by no group: a new directory, and a file outside providers' patterns.
            "providers/9router.feature",
            "somewhere-new/deep/thing.feature",
            "threads/settle.feature",
        ]
        with tempfile.TemporaryDirectory() as folder:
            repo = pathlib.Path(folder)
            script = repo / ".github/scripts/ci-changes.sh"
            script.parent.mkdir(parents=True)
            shutil.copy(SCRIPT, script)
            for file in files:
                (repo / "features" / file).parent.mkdir(parents=True, exist_ok=True)
                (repo / "features" / file).write_text("Feature: before\n")
            git = ["git", "-c", "user.name=CI", "-c", "user.email=ci@example.com"]
            run("git", "init", "-q", cwd=repo)
            run("git", "add", ".", cwd=repo)
            run(*git, "commit", "-qm", "before", cwd=repo)
            selected = {}
            for file in files:
                (repo / "features" / file).write_text("Feature: after\n")
                run(*git, "commit", "-qam", file, cwd=repo)
                [group] = groups("check", script, repo)
                self.assertIn(file, run(script, "files", group, cwd=repo).splitlines())
                selected[file] = group
        self.assertEqual(selected["providers/9router.feature"], "rest")
        self.assertEqual(selected["somewhere-new/deep/thing.feature"], "rest")


class UnitChunks(unittest.TestCase):
    def test_the_mc_tests_jobs_run_every_chunk_once(self):
        workflow = (ROOT / ".github/workflows/ci.yml").read_text()
        job = re.search(r"^  mc:\n(.*?)^  \S", workflow, re.M | re.S)[1]
        pairs = re.findall(r"^ +- \{ first: (\d+), second: (\d+) \}$", job, re.M)
        steps = re.findall(r"mc-test-chunk\.sh \$\{\{ matrix\.(\w+) \}\} (\d+)'", job)
        self.assertEqual([name for name, _ in steps], ["first", "second"])
        [of] = {int(of) for _, of in steps}
        self.assertEqual(sorted(int(k) for pair in pairs for k in pair), list(range(1, of + 1)))


if __name__ == "__main__":
    unittest.main()
