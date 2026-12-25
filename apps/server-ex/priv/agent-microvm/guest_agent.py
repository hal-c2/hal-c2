#!/usr/bin/python3
import json
import os
import queue
import socket
import struct
import subprocess
import threading

CONTROL_PORT = 1024
EGRESS_PORT = 1025
MC_PORT = 1026
MAX_FRAME = 8 * 1024 * 1024
STDIN = 1
STDIN_EOF = 2
STDOUT = 1
STDERR = 2
EXIT = 3


def read_exact(stream, size):
    chunks = []
    left = size
    while left:
        chunk = stream.recv(left)
        if not chunk:
            raise EOFError("the host closed the control connection")
        chunks.append(chunk)
        left -= len(chunk)
    return b"".join(chunks)


def send_frame(stream, lock, channel, data=b""):
    if len(data) > MAX_FRAME:
        raise ValueError("microVM frame too large")
    with lock:
        stream.sendall(bytes([channel]) + struct.pack("!I", len(data)) + data)


def copy_output(stream, lock, channel, source):
    try:
        while True:
            data = source.read(65536)
            if not data:
                break
            send_frame(stream, lock, channel, data)
    except (BrokenPipeError, OSError):
        pass
    finally:
        source.close()


def bridge(direction, target):
    try:
        while True:
            data = direction.recv(65536)
            if not data:
                try:
                    target.shutdown(socket.SHUT_WR)
                except OSError:
                    pass
                break
            target.sendall(data)
    except OSError:
        pass


def connect_vsock(port):
    guest = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    guest.connect((socket.VMADDR_CID_HOST, port))
    return guest


def serve_tcp(port, vsock_port, errors):
    try:
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", port))
        listener.listen(128)
    except OSError as error:
        errors.put(error)
        return

    def accept():
        while True:
            try:
                local, _ = listener.accept()
                remote = connect_vsock(vsock_port)
            except OSError as error:
                errors.put(error)
                break
            threading.Thread(target=bridge, args=(local, remote), daemon=True).start()
            threading.Thread(target=bridge, args=(remote, local), daemon=True).start()

    threading.Thread(target=accept, daemon=True).start()


# Where a share wider than what the agent was given is mounted: the parent of a
# single file, or the folder many read-only paths come from. The agent runs as the
# user who owns those files, so only this folder's own mode keeps it out.
STAGING = "/run/hal-c2/mounts"


def mount_share(mount, staged_mounts):
    path = mount["path"]
    if not path.startswith("/") or "\0" in path:
        raise ValueError("invalid guest mount path")
    mode = "ro" if mount["mode"] == "ro" else "rw"
    staged = mount.get("staged", False)
    target = os.path.join(STAGING, mount["tag"]) if staged else path
    if staged and mount["tag"] in staged_mounts:
        target = staged_mounts[mount["tag"]]
    else:
        if staged:
            # `makedirs` gives its mode to the last folder alone, which the share then
            # covers with the shared folder's own.
            os.makedirs(STAGING, exist_ok=True)
            os.chmod(STAGING, 0o700)
        os.makedirs(target, mode=0o700, exist_ok=True)
        subprocess.run(
            ["mount", "-t", "virtiofs", "-o", mode, mount["tag"], target],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if staged:
            staged_mounts[mount["tag"]] = target
    if staged:
        source = mount.get("source")
        if not source or source.startswith("/") or ".." in source.split("/"):
            raise ValueError("invalid staged mount source")
        if mount["kind"] == "file":
            os.makedirs(os.path.dirname(path), mode=0o755, exist_ok=True)
            with open(path, "a"):
                pass
        else:
            os.makedirs(path, mode=0o755, exist_ok=True)
        subprocess.run(["mount", "--bind", os.path.join(target, source), path], check=True)
        if mode == "ro":
            subprocess.run(["mount", "-o", "remount,ro,bind", path], check=True)


def drop_privileges(uid, gid):
    def apply():
        os.setgroups([])
        os.setgid(gid)
        os.setuid(uid)
        os.setsid()
        os.umask(0o022)

    return apply


def run_launch(control, launch):
    staged_mounts = {}
    for mount in sorted(launch["mounts"], key=lambda item: item["path"].count("/")):
        mount_share(mount, staged_mounts)

    env = {str(key): str(value) for key, value in launch["env"].items()}
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    home = env.get("HOME")
    if home and home.startswith("/"):
        os.makedirs(home, mode=0o700, exist_ok=True)
        try:
            os.chown(home, launch["uid"], launch["gid"])
            os.chmod(home, 0o700)
        except PermissionError:
            pass

    errors = queue.Queue()
    serve_tcp(launch["proxy_port"], EGRESS_PORT, errors)
    serve_tcp(launch["mc_port"], MC_PORT, errors)
    if not errors.empty():
        raise errors.get()

    process = subprocess.Popen(
        launch["argv"],
        cwd=launch["cwd"],
        env=env,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        bufsize=0,
        preexec_fn=drop_privileges(launch["uid"], launch["gid"]),
    )
    return process


def main():
    listener = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind((socket.VMADDR_CID_ANY, CONTROL_PORT))
    listener.listen(1)
    control, _ = listener.accept()
    size = struct.unpack("!I", read_exact(control, 4))[0]
    if size > MAX_FRAME:
        raise ValueError("launch request too large")
    launch = json.loads(read_exact(control, size))
    lock = threading.Lock()

    try:
        process = run_launch(control, launch)
    except Exception as error:
        send_frame(control, lock, STDERR, f"hal-c2 guest: {error}\n".encode())
        send_frame(control, lock, EXIT, struct.pack("!i", 125))
        return

    stdout = threading.Thread(
        target=copy_output, args=(control, lock, STDOUT, process.stdout), daemon=True
    )
    stderr = threading.Thread(
        target=copy_output, args=(control, lock, STDERR, process.stderr), daemon=True
    )
    stdout.start()
    stderr.start()

    def read_stdin():
        try:
            while True:
                header = read_exact(control, 5)
                channel = header[0]
                size = struct.unpack("!I", header[1:])[0]
                if size > MAX_FRAME:
                    raise ValueError("stdin frame too large")
                data = read_exact(control, size) if size else b""
                if channel == STDIN:
                    process.stdin.write(data)
                    process.stdin.flush()
                elif channel == STDIN_EOF:
                    process.stdin.close()
                    break
                else:
                    raise ValueError("unknown host frame")
        except (EOFError, BrokenPipeError, OSError, ValueError):
            try:
                process.stdin.close()
            except OSError:
                pass

    threading.Thread(target=read_stdin, daemon=True).start()
    status = process.wait()
    stdout.join()
    stderr.join()
    if status < 0:
        status = 128 + (-status)
    send_frame(control, lock, EXIT, struct.pack("!i", status))


if __name__ == "__main__":
    try:
        main()
    finally:
        os.sync()
        os.system("poweroff -f")
