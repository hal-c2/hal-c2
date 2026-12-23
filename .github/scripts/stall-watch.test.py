"""stall-watch.sh ends a test run that goes silent and leaves every other run alone."""

import os
import pathlib
import subprocess
import unittest

SCRIPT = pathlib.Path(__file__).with_name("stall-watch.sh")
STARTED = 'echo "     Running tests/hub.rs (target/debug/deps/hub-1)"; echo "running 9000 tests"; '


def watch(command, stall="2"):
    return subprocess.run(
        [SCRIPT, "bash", "-c", command],
        env={**os.environ, "STALL_SECONDS": stall, "MEMORY_SECONDS": "60"},
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=60,
    )


class StallWatch(unittest.TestCase):
    # The log after the first `running N tests` is far longer than a pipe holds, as a
    # real run's is: a guard whose reader stops at that line must still say yes.
    def test_a_silent_run_with_a_long_log_is_ended_and_named(self):
        run = watch(
            STARTED
            + 'for ((i = 0; i < 9000; i++)); do echo "test a::long::test_name_number_$i ... ok"; done; '
            + 'echo "test a::stuck has been running for over 60 seconds"; exec sleep 40'
        )
        self.assertEqual(run.returncode, 1)
        self.assertIn("::error title=The tests stalled::", run.stdout)
        self.assertIn("Still running: a::stuck. In: tests/hub.rs", run.stdout)
        self.assertIn("test_name_number_8999 ... ok", run.stdout)

    def test_silence_before_the_first_test_is_not_a_stall(self):
        run = watch('echo "   Compiling hub v0.1.0"; sleep 5; ' + STARTED + "exit 0", stall="1")
        self.assertEqual(run.returncode, 0)
        self.assertNotIn("stalled", run.stdout)

    def test_output_and_exit_code_are_the_commands(self):
        run = watch(STARTED + 'echo "a failure" >&2; exit 101')
        self.assertEqual(run.returncode, 101)
        self.assertIn("a failure", run.stdout)


if __name__ == "__main__":
    unittest.main()
