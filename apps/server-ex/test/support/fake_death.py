# Lets a step end a fake provider in the middle of a turn, as a program that dies does:
# on SIGUSR2 it prints "says" to stderr and exits with "code", both read from the JSON
# file $FAKE_DEATH names (`HalC2.Steps.Providers.Endings`).
import json, os, signal, sys


def die(*_):
    with open(os.environ["FAKE_DEATH"]) as f:
        death = json.load(f)
    # Written as bytes: what a dying program prints need not be text.
    os.write(2, (death.get("says", "") + "\n").encode())
    os._exit(death["code"])


if os.environ.get("FAKE_DEATH"):
    signal.signal(signal.SIGUSR2, die)
