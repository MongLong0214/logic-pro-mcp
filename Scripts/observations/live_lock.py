#!/usr/bin/env python3
"""One live run at a time: the lock every job that drives Logic holds while it does.

Logic is one process with one language and one open project. A campaign that switches it to Japanese
while another job reads the Korean menu bar does not fail loudly; it reads the wrong language and files
it as a measurement. So whoever is about to touch Logic takes this lock first, and whoever finds it held
does not start -- it reports who holds it and exits.

    live_lock.py acquire OWNER [--wait SECONDS]   exit 0 and print the lock token; exit 1 if held
    live_lock.py release TOKEN                    release a lock this process tree owns (pid in file)
    live_lock.py holder                           print the holder as JSON, or `free`; exit 0 if free

The verifier and the campaigns use the same absolute LPM_LIVE_LOCK, O_EXCL, recovery and release
protocol. An unreadable file is busy. In particular a partial write is never permission to start.
"""
from hashlib import sha256
import contextlib
import json
import os
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from verify.live import exclusive  # noqa: E402

lock_path = exclusive.lock_path
_taken = {}


def holder(path=None):
    """Treat an unconfigured, unreadable or foreign lock as busy."""
    try:
        found = exclusive.read_lock(path)
    except exclusive.LockPathUnset as exc:
        return {"owner": str(exc), "pid": None, "stale": False}
    if found["exists"] is False:
        return None
    info = found.get("holder") or {}
    return {"owner": info.get("purpose", "unknown"), "pid": found.get("pid"), "pane_pid": info.get("pane_pid"),
            "stale": found.get("stale", False), "live": found.get("pid_alive") is True}


def acquire(owner, pid=None, path=None, wait=0):
    try:
        path = path or lock_path()
    except exclusive.LockPathUnset:
        return False
    deadline = time.monotonic() + wait
    while True:
        taken = exclusive.acquire(owner, path=path, owner_pid=pid)
        if taken["acquired"]:
            _taken[path] = taken
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        time.sleep(min(2, remaining))


def release(pid=None, path=None):
    path = path or lock_path()
    taken = _taken.get(path)
    if not taken or taken["holder"]["pid"] != (pid or os.getpid()):
        return False
    return exclusive.release(_taken.pop(path))["released"]


def delegate(pane_pid):
    """Name the detached pane on our live lease before acknowledging its launch."""
    path = lock_path()
    taken = _taken.get(path)
    if not taken or taken["holder"]["pid"] != os.getpid() or type(pane_pid) is not int or pane_pid <= 1:
        return False
    try:
        if os.getpgid(pane_pid) != pane_pid:
            return False
    except OSError:
        return False
    found = exclusive.read_lock(path)
    current = found.get("holder")
    if not exclusive.same_lock(taken, found) or ("pane_pid" in current and exclusive.pane_alive(current["pane_pid"]) is not False):
        return False
    updated = dict(current, pane_pid=pane_pid)
    with tempfile.NamedTemporaryFile("w", dir=os.path.dirname(path), delete=False, encoding="utf-8") as tmp:
        json.dump(updated, tmp)
        stat = os.fstat(tmp.fileno())
    os.replace(tmp.name, path)
    taken["identity"] = [stat.st_dev, stat.st_ino]
    taken["holder"] = updated
    return True


def inherited(path=None):
    """An environment PID alone never authorizes an unrelated process to drive Logic."""
    value = os.environ.get("LPM_LIVE_LOCK_INHERITED", "")
    info = holder(path)
    if not info or not info.get("live") or value != str(info["pid"]):
        return False
    # tmux panes are not children of the agent. During a gate only that pane's
    # own tree inherits the lease, even if the agent dies before the pane exits.
    owner = info.get("pane_pid") or info["pid"]
    pid = os.getpid()
    while pid > 1:
        if pid == owner:
            return True
        parent = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "ppid="], capture_output=True, text=True)
        if parent.returncode or not parent.stdout.strip().isdigit() or int(parent.stdout) == pid:
            return False
        pid = int(parent.stdout)
    return False


def take(owner):
    """The guard every entry point that drives Logic calls first.

    Returns `(True, release)` when this process may drive Logic (it took the lock, or the campaign that
    started it already holds it), `(False, message)` when somebody else alive holds it. `release()` is
    always safe to call, once, when the work is done.
    """
    if inherited():
        return True, lambda: None
    if acquire(owner, pid=os.getpid()):
        stack = contextlib.ExitStack()
        stack.callback(release, pid=os.getpid())
        try:
            stack.enter_context(exclusive.reserve_logic())
        except OSError as exc:
            stack.close()
            return False, f"could not reserve Logic: {exc}"
        return True, stack.close
    held = holder() or {}
    return False, f"another live run holds Logic ({held.get('owner')}, pid {held.get('pid')}); nothing was touched"


def shell_token(claim):
    """Carry both the original file identity and complete holder across shell calls."""
    body = json.dumps([claim["identity"], claim["holder"]], sort_keys=True)
    return sha256(body.encode()).hexdigest()


def main(argv):
    if not argv:
        print(__doc__)
        return 2
    cmd = argv[0]
    if cmd == "holder":
        info = holder()
        if info is None or info.get("stale"):
            print("free")
            return 0
        print(json.dumps(info))
        return 1
    if cmd == "acquire":
        wait = int(argv[argv.index("--wait") + 1]) if "--wait" in argv else 0
        # The PARENT's pid: this process exits at once, and a lock held by a dead pid is stale by rule.
        owner_pid = os.getppid()
        if inherited():
            print("inherited")
            return 0
        if acquire(argv[1] if len(argv) > 1 else "unknown", pid=owner_pid, wait=wait):
            print(shell_token(_taken[lock_path()]))
            return 0
        print(json.dumps(holder()))
        return 1
    if cmd == "release":
        token = argv[1] if len(argv) == 2 else None
        if token == "inherited":
            return 0
        found = exclusive.read_lock(lock_path())
        if not token or found.get("pid") != os.getppid() or token != shell_token(found):
            return 1
        taken = dict(found, acquired=True)
        return 0 if exclusive.release(taken)["released"] else 1
    print(f"unknown command {cmd!r}")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
