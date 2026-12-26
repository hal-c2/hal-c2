#!/usr/bin/env python3
# Holds a real `git clone` at one point until the test says how it goes on.
#
#   As an ext:: transport, it holds the fetch:
#     ext::python3 clone_gate.py PORT TOKEN %S /path/to/bare.git
#   As a smudge filter (filter.<name>.smudge), it holds the checkout of a file:
#     python3 clone_gate.py PORT TOKEN
#   where a TOKEN of @cwd is the name of the folder being checked out.
#
# It connects to the test on 127.0.0.1:PORT, sends TOKEN and a newline, and reads one
# line back: "ok" goes on (runs git's upload pack on the repository, or passes the
# file through), anything else fails with that line as git's error. The test closing
# the connection fails the gate. Like any helper git starts, the gate ends once git
# is gone (the end of its stdout git reads closes), so a killed git is reported.
#
# "hold" first instead has a held gate outlive the git it holds, as a helper git
# started that has not exited yet: the gate says "held" once it has left git's process
# group, so killing that does not end it, then "gone" once git is, and waits for the test
# to close the connection.
#
# "say WORDS" first has a held gate write WORDS, with no line end, as git's error output.
# The gate goes on as before.
#
# "leave DIR" first has a held gate leave a helper behind: a process in a session of its
# own, with DIR as its working directory, holding none of git's pipes, which git's end
# does not end. It connects as the gate "helper", says its pid, and writes a file for
# each line "write PATH", saying when it is done. It ends with its connection, or when
# killed. The gate goes on as before.
import os
import select
import shutil
import socket
import sys

# Only stdin, stdout and stderr: git leaks its own ends of the gate's pipes, from
# descriptor 3 up, and holding the one that reads its stdout would keep the gate from
# seeing git go.
os.closerange(3, os.sysconf("SC_OPEN_MAX"))

port, token = int(sys.argv[1]), sys.argv[2]
if token == "@cwd":
    token = os.path.basename(os.getcwd())
conn = socket.create_connection(("127.0.0.1", port))
conn.sendall((token + "\n").encode())


def line(conn=conn):
    # Unbuffered, so a line the test sent next is still there for poll to see.
    got = b""
    while not got.endswith(b"\n"):
        byte = conn.recv(1)
        if not byte:
            break
        got += byte
    return got.decode().strip()


def helper(dir):
    os.setsid()
    os.chdir(dir)
    conn.close()
    null = os.open(os.devnull, os.O_RDWR)
    for fd in range(3):
        os.dup2(null, fd)
    test = socket.create_connection(("127.0.0.1", port))
    test.sendall(b"helper\n%d\n" % os.getpid())
    while order := line(test):
        with open(order.removeprefix("write "), "w") as file:
            file.write("a helper's")
        test.sendall(b"done\n")


# git gone: nothing reads stdout any more (POLLERR), or, as a transport behind
# `git remote-ext`, which outlives git, stdin closes (POLLHUP; git sends nothing
# before the gate's answer). A smudge filter's stdin closes after the file's content.
poll = select.poll()
poll.register(conn, select.POLLIN)
poll.register(sys.stdout.fileno(), 0)
transport = len(sys.argv) > 3
if transport:
    poll.register(sys.stdin.fileno(), 0)

hold = False
while True:
    if any(fd != conn.fileno() for fd, _ in poll.poll()):
        if hold:
            conn.sendall(b"gone\n")
            line()
        sys.exit(1)
    verdict = line()
    if verdict.startswith("leave "):
        if os.fork() == 0:
            try:
                helper(verdict.removeprefix("leave "))
            finally:
                os._exit(0)
        continue
    if verdict.startswith("say "):
        sys.stderr.write(verdict.removeprefix("say "))
        sys.stderr.flush()
        continue
    if verdict != "hold":
        break
    # Out of git's process group, which a stopped clone is killed with, as a
    # helper that went off on its own.
    os.setsid()
    hold = True
    conn.sendall(b"held\n")

if verdict != "ok":
    sys.stderr.write("fatal: %s\n" % (verdict or "the gate closed"))
    sys.exit(1)

if transport:
    service, repository = sys.argv[3], sys.argv[4]
    os.execvp(service, [service, repository])
else:
    shutil.copyfileobj(sys.stdin.buffer, sys.stdout.buffer)
