"""hub-in-parts.sh runs every hub test exactly once, and fails when a part does."""

import os
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name("hub-in-parts.sh")

# A test program as libtest answers: it lists its tests, or runs those named.
# One that ends in `_bad` fails; `$DEAF` is a test it lists but never selects.
PROGRAM = """#!/usr/bin/env python3
import os, sys
tests = os.environ["TESTS"].split()
args = sys.argv[1:]
names = [a for a in args if not a.startswith("--") and a != "terse"]
chosen = [t for t in tests if not names or t in names and t != os.environ.get("DEAF")]
if "--list" in args:
    print("".join(t + ": test\\n" for t in chosen), end="")
    sys.exit()
print(f"running {len(chosen)} tests")
with open(os.environ["RAN"], "a") as ran:
    ran.write(" ".join(chosen) + "\\n")
sys.exit(101 if any(t.endswith("_bad") for t in chosen) else 0)
"""


class HubInParts(unittest.TestCase):
    def run_program(self, tests, *args, name="hub-0123", **env):
        with tempfile.TemporaryDirectory() as home:
            program = pathlib.Path(home, name)
            program.write_text(PROGRAM)
            program.chmod(0o755)
            ran = pathlib.Path(home, "ran")
            ran.touch()
            run = subprocess.run(
                [SCRIPT, program, *args],
                env={**os.environ, "TESTS": " ".join(tests), "RAN": str(ran), "PART_TESTS": "2", **env},
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                timeout=60,
            )
            return run, [line.split() for line in ran.read_text().splitlines()]

    def test_every_test_runs_once_with_its_whole_module(self):
        tests = ["a::1", "b::1", "b::2", "b::3", "c::1", "d::x::1"]
        run, parts = self.run_program(tests)
        self.assertEqual(run.returncode, 0, run.stdout)
        self.assertEqual(parts, [["a::1", "b::1", "b::2", "b::3"], ["c::1", "d::x::1"]])
        self.assertIn("ran all 6 tests in 2 parts", run.stdout)

    def test_a_failure_in_one_part_fails_the_run_and_the_rest_still_run(self):
        run, parts = self.run_program(["a::1_bad", "a::2", "b::1", "b::2"])
        self.assertEqual(run.returncode, 101)
        self.assertEqual(len(parts), 2)

    def test_a_test_the_program_would_not_run_fails(self):
        run, _ = self.run_program(["a::1", "a::2", "b::1"], DEAF="b::1")
        self.assertEqual(run.returncode, 1, run.stdout)
        self.assertIn("does not select", run.stdout)

    def test_other_programs_and_chosen_tests_run_as_asked(self):
        tests = ["a::1", "a::2", "b::1", "b::2"]
        _, parts = self.run_program(tests, name="hubris-1")
        self.assertEqual(parts, [tests])
        _, parts = self.run_program(tests, "--exact", "b::1")
        self.assertEqual(parts, [["b::1"]])


if __name__ == "__main__":
    unittest.main()
