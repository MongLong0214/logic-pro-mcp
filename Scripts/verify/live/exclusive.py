"""Own the live lane: one Logic, one driver.

Two things make a live run's readings belong to that run, and this module is both:

1. `LIVE.lock`, created with O_CREAT|O_EXCL so exactly one creator wins, holding the pid, host and
   purpose of whoever holds it. Its path is the environment variable `LPM_LIVE_LOCK`, which the
   coordinator exports as `$S/LIVE.lock` and the tests point elsewhere. There is no default: a
   default names one scratchpad, and a process started with another would take another lock and
   lose exclusivity without a word (plan-p0b2 D7). Unset, empty or relative, `lock_path` refuses.
   A lock is STALE once its pid and any delegated pane group are gone on this host. A lock with no
   pid (`touch LIVE.lock`, which is how scratchpad/live291.sh takes it) cannot be proven stale and
   is treated as held.
2. No other active LogicProMCP server and no `.xctest` bundle may be running. Either one opens virtual MCU
   ports of the same name and drives the real Logic (reference_suite_spawns_server_that_steals_
   mcu_ports: the release qualification suite drove Logic for ~350 s and left the marker list open).
   The process test is the one scratchpad/live291.sh:12 used, extended to the names binary.py gives
   its copies.

Every function returns raw observations. `claim()` is the context manager a live run uses: it waits
(bounded) for the lock to be absent, takes it, refuses when a competing process is up, and releases
in a `finally`.
"""

import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
import socket
import time
import tempfile

from . import obs

LOCK_ENV = "LPM_LIVE_LOCK"

#: A server: the executable's basename starts with LogicProMCP (the build product, the copies
#: binary.py makes as LogicProMCP-<sha>-<sha256>, and live291.sh's -candidate/-control copies).
SERVER_EXECUTABLE = re.compile(r"^LogicProMCP(?:$|[-_.])")
#: A running test bundle's executable: <name>.xctest/Contents/MacOS/<name>. Matched on the
#: executable path only, so a compiler or linker whose arguments mention the test target's build
#: directory (`LogicProMCPPackageTests.build/...`) is never a test bundle.
XCTEST_EXECUTABLE = re.compile(r"\.xctest/Contents/MacOS/[^/]+$")
#: A runner argument that names this package's test bundle (the bundle or a path inside it).
OUR_BUNDLE_ARG = re.compile(r"(?:^|/)LogicProMCPPackageTests\.xctest(?:/|$)")
#: Seconds a stale-lock recovery waits for the recovery flock; recoveries take milliseconds.
RECOVER_WAIT_S = 10.0


class LockPathUnset(Exception):
    """LPM_LIVE_LOCK does not name an absolute path, so there is no one lock to take."""


def lock_path():
    """The lock's path from LPM_LIVE_LOCK; LockPathUnset when it is unset, empty or relative (a
    relative path is a different lock in every working directory)."""
    path = os.environ.get(LOCK_ENV) or ""
    if not os.path.isabs(path):
        raise LockPathUnset(f"{LOCK_ENV} is {'not set' if not path else f'relative ({path!r})'}; "
                            f"export it as the coordinator's absolute LIVE.lock path, since a "
                            f"default would be a different lock for a process started elsewhere")
    return path


def pid_alive(pid):
    """True, False, or None when the question cannot be answered."""
    if not isinstance(pid, int) or pid <= 0:
        return None
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return None
    return True


def pane_alive(pid, alive=pid_alive):
    """Noninteractive tmux commands share their pane's group. A child can outlive the shell."""
    if type(pid) is not int or pid <= 1:
        return None
    living = alive(pid)
    if living is not False:
        return living
    try:
        os.killpg(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return None
    return True


def read_lock(path=None, alive=pid_alive):
    """What the lock file says, raw, and whether its holder is provably gone.

    `stale` is True only when the lock names a pid, on THIS host, that `alive` reports dead. A lock
    from another host, with no pid, or unparseable is never stale: it cannot be proven so.
    """
    path = path or lock_path()
    try:
        with open(path, "rb") as handle:
            stat = os.fstat(handle.fileno())
            raw = handle.read()
    except FileNotFoundError:
        return {"path": path, "exists": False}
    except OSError as exc:
        return {"path": path, "exists": None, "cause": repr(exc)}
    text = raw.decode("utf-8", "replace")
    try:
        holder = json.loads(text) if text.strip() else None
    except ValueError:
        holder = None
    if not isinstance(holder, dict):
        holder = None
    pid = holder.get("pid") if holder else None
    host = holder.get("host") if holder else None
    same_host = host == socket.gethostname() if host is not None else None
    living = alive(pid) if isinstance(pid, int) and same_host else None
    # A detached Aqua pane can outlive the drift agent. Recovery requires both to be gone.
    if living is False and "pane_pid" in holder:
        pane = holder["pane_pid"]
        living = pane_alive(pane, alive)
    return {"path": path, "exists": True, "raw": text, "holder": holder, "pid": pid, "host": host,
            "same_host": same_host, "pid_alive": living, "stale": living is False,
            "identity": [stat.st_dev, stat.st_ino]}


def _write_exclusive(path, body):
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
    try:
        os.write(fd, body)
        stat = os.fstat(fd)
        return [stat.st_dev, stat.st_ino]
    finally:
        os.close(fd)


def recover_path(path):
    """The companion file stale recovery is serialized on. It is never deleted, so every
    recoverer locks the same inode; the lock itself keeps its existence-based protocol, which
    shell workers wait on with `[ -e LIVE.lock ]`."""
    return path + ".recover"


def _recover_stale(path, found, alive):
    """Move `found` aside only if, under an exclusive flock on recover_path, the file at `path` is
    still that same stale lock (same device, inode and bytes). Bounded; raw record."""
    record = {"recover_path": recover_path(path), "was": found}
    fd = os.open(recover_path(path), os.O_CREAT | os.O_RDWR, 0o644)
    try:
        def try_flock():
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except BlockingIOError:
                return None

        waited = obs.wait_until(try_flock, RECOVER_WAIT_S, interval_s=0.05)
        record["flock"] = {k: waited[k] for k in ("timed_out", "elapsed_s", "polls")}
        if waited["timed_out"]:
            record["moved_to"], record["cause"] = None, "the recovery flock was not obtained"
            return record
        try:
            again = read_lock(path, alive=alive)
            record["reread"] = again
            same = (again.get("exists") and again.get("stale")
                    and again.get("identity") == found.get("identity")
                    and again.get("raw") == found.get("raw"))
            if not same:
                record["moved_to"], record["cause"] = None, "the lock changed before recovery"
                return record
            aside = f"{path}.stale-{found.get('pid')}-{time.time_ns()}"
            os.rename(path, aside)
            record["moved_to"] = aside
            return record
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)


def acquire(purpose, path=None, break_stale=True, alive=pid_alive, *, owner_pid=None):
    """Take the lock once, or say who has it. Never waits beyond the bounded recovery flock.

    A stale lock (see `read_lock`) is moved aside to `<path>.stale-<pid>-<ns>` by
    `_recover_stale`, which re-reads it under a flock and moves it only if it is still the same
    stale file; then the exclusive create is tried once more. A recoverer that read the stale lock
    before another recovered it and created its own therefore finds a different file and does not
    move it (PR #1033 review R3), and two that both find the path empty race on O_EXCL, which
    exactly one wins.
    """
    path = path or lock_path()
    token = f"{os.getpid()}-{time.time_ns()}"
    # A short-lived CLI can hold the file for the shell that launched it.
    holder = {"pid": os.getpid() if owner_pid is None else owner_pid, "host": socket.gethostname(), "purpose": purpose,
              "token": token, "created_unix": time.time()}
    body = json.dumps(holder, sort_keys=True).encode("utf-8")
    broken = None
    for attempt in (0, 1):
        try:
            identity = _write_exclusive(path, body)
            return {"acquired": True, "identity": identity, "path": path, "holder": holder, "broke_stale": broken,
                    "attempts": attempt + 1}
        except FileExistsError:
            found = read_lock(path, alive=alive)
            if attempt == 0 and break_stale and found.get("stale"):
                broken = _recover_stale(path, found, alive)
                continue
            return {"acquired": False, "path": path, "found": found, "broke_stale": broken,
                    "attempts": attempt + 1}
        except OSError as exc:
            return {"acquired": False, "path": path, "cause": repr(exc), "attempts": attempt + 1}
    return {"acquired": False, "path": path, "broke_stale": broken, "attempts": 2}


def same_lock(taken, found):
    return (taken.get("acquired") and taken.get("identity") is not None
            and taken["identity"] == found.get("identity")
            and taken.get("holder") and taken["holder"] == found.get("holder"))


def release(taken):
    """Remove the lock only if it is still the one `taken` wrote; say what was there."""
    path = taken.get("path")
    if not taken.get("acquired") or not path:
        return {"released": False, "cause": "this handle never held the lock"}
    found = read_lock(path)
    if not found.get("exists"):
        return {"released": False, "cause": "the lock was already gone", "found": found}
    if not same_lock(taken, found):
        return {"released": False, "cause": "the lock now belongs to someone else", "found": found}
    pane = (found.get("holder") or {}).get("pane_pid")
    if pane is not None and pane_alive(pane) is not False:
        return {"released": False, "cause": "the delegated pane is still live", "found": found}
    try:
        os.unlink(path)
    except OSError as exc:
        return {"released": False, "cause": repr(exc), "found": found}
    return {"released": True, "path": path, "exists_after": os.path.exists(path)}


def wait_and_acquire(purpose, timeout_s, interval_s=5.0, path=None, alive=pid_alive, break_stale=True):
    """Wait (bounded) for the lock to be absent or stale, then take it. Returns every poll. With
    `break_stale` False a stale lock is waited on like a held one, and never moved aside."""
    path = path or lock_path()
    attempts = []

    def attempt():
        result = acquire(purpose, path=path, break_stale=break_stale, alive=alive)
        attempts.append({"t": obs.now(), **{k: v for k, v in result.items() if k != "holder"}})
        return result

    waited = obs.wait_until(attempt, timeout_s, interval_s, done=lambda r: r.get("acquired"))
    last = waited["last"]
    return {**last, "timed_out": waited["timed_out"], "waited_s": waited["elapsed_s"],
            "polls": waited["polls"], "attempts_log": attempts}


def process_table():
    """`ps` raw, bounded, twice: once for the executable path, once for the argument vector.

    Two calls because `comm` and `args` can both contain spaces (`Logic Pro`), so one line holding
    both cannot be split back apart. They are joined by pid.
    """
    return {"comm": obs.run(["/bin/ps", "-axww", "-o", "pid=,ppid=,comm="], 15),
            "args": obs.run(["/bin/ps", "-axww", "-o", "pid=,args="], 15)}


def parse_process_table(comm_text, args_text=""):
    args = {}
    for line in (args_text or "").splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and parts[0].isdigit():
            args[int(parts[0])] = parts[1]
    rows = []
    for line in (comm_text or "").splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) < 3 or not parts[0].isdigit() or not parts[1].isdigit():
            continue
        pid = int(parts[0])
        rows.append({"pid": pid, "ppid": int(parts[1]), "comm": parts[2], "args": args.get(pid, "")})
    return rows


#: The runners that load a test bundle named in their arguments.
TEST_RUNNERS = ("xctest", "swiftpm-testing-helper")


def _candidates(rows, own_pids=()):
    """Servers and test bundles in a parsed process table, minus the pids this run started.

    Both are matched on the EXECUTABLE, never on substrings of the command line: a harness whose argv
    names a binary path is not a server, and a compile job (swift-frontend, swift-driver,
    swift-build, swiftc, clang, ld) whose argv names the test target's build directory is not a
    test bundle. A test bundle is an executable inside a `.xctest`, or xctest /
    swiftpm-testing-helper running with LogicProMCPPackageTests.xctest as an argument.
    """
    out = []
    for row in rows:
        if row["pid"] in own_pids:
            continue
        exe = row["comm"]
        base = os.path.basename(exe)
        if SERVER_EXECUTABLE.search(base):
            out.append({**row, "kind": "LogicProMCP server"})
        elif XCTEST_EXECUTABLE.search(exe) or (
                base in TEST_RUNNERS
                and any(OUR_BUNDLE_ARG.search(a) for a in (row.get("args") or "").split()[1:])):
            out.append({**row, "kind": "test bundle"})
    return out


def logic_path():
    """Same per-user temporary directory as VirtualMIDIEndpointIdentity. Foundation takes it from the system (confstr
    _CS_DARWIN_USER_TEMP_DIR, 65537) and never from TMPDIR, which some clients change.
    """
    directory = os.path.realpath(os.confstr(65537) if os.uname().sysname == "Darwin" else tempfile.gettempdir())
    return os.path.join(directory, "logic-pro-mcp-logic-in-use.lock")


@contextlib.contextmanager
def reserve_logic(*, pipeline_pid=None):
    """Never unlink the inode. Idle servers already have it open."""
    fd = os.open(logic_path(), os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            # The isolated test may already be inside the pipeline's
            # reservation. Its ancestry was checked by _pipeline_ancestor.
            if pipeline_pid is None or os.read(fd, 32) != str(pipeline_pid).encode("ascii"):
                raise
            yield
            return
        os.ftruncate(fd, 0)
        owner = str(os.getpid()).encode("ascii")
        if os.write(fd, owner) != len(owner):
            raise OSError("short Logic reservation write")
        try:
            yield
        finally:
            os.ftruncate(fd, 0)
    finally:
        os.close(fd)


def idle_servers(pids):
    """lsof emits one NUL-delimited field set per process or file, ending in newline.
    Only a readable numeric descriptor on this exact path can establish idleness.
    """
    if not pids:
        return set()
    try:
        result = obs.run(["/usr/sbin/lsof", "-nP", "-F0pfln", "-p", ",".join(map(str, pids))], 5)
    except UnicodeError:
        return set()
    if result["returncode"] != 0 or result.get("stderr") or not result["stdout"].endswith("\0\n"):
        return set()
    path = logic_path()
    pid = None
    idle, locked = set(), set()
    for record in result["stdout"].split("\0\n"):
        fields = {f[0]: f[1:] for f in record.split("\0") if f}
        if "p" in fields:
            pid = int(fields["p"]) if fields["p"].isdigit() else None
        elif (pid in pids and fields.get("f", "").isdigit()
              and fields.get("n") == path):
            # Active descendants have no flock of their own. A second
            # reference also covers lsof builds that omit advisory locks.
            if pid in idle or fields.get("l", "").strip():
                locked.add(pid)
            else:
                idle.add(pid)
    return idle - locked


def competing(rows, own_pids=()):
    candidates = _candidates(rows, own_pids)
    idle = idle_servers([r["pid"] for r in candidates if r["kind"] == "LogicProMCP server"])
    return [r for r in candidates if r["pid"] not in idle]


def competing_now(own_pids=()):
    """The live answer: a raw process table and what in it competes for the MCU ports."""
    table = process_table()
    if table["comm"]["returncode"] != 0 or table["args"]["returncode"] != 0:
        return obs.unreadable("ps did not answer", ps=table)
    rows = parse_process_table(table["comm"]["stdout"], table["args"]["stdout"])
    if not rows:
        return obs.unreadable("ps answered with no parseable rows", ps=table)
    return obs.readable(competing(rows, own_pids), rows_seen=len(rows))


def _parent_argv():
    """Read only the direct parent's counted argument vector. Never log its contents."""
    import ctypes
    import sys
    if sys.platform != "darwin":
        return None
    # Darwin KERN_PROCARGS2 starts with argc, executable and padding.
    # Stop after argc strings. The data after them is not an argument.
    pid = os.getppid()
    mib = (ctypes.c_int * 3)(1, 49, pid)
    capacity = os.sysconf("SC_ARG_MAX")
    if not 0 < capacity <= 8 * 1024 * 1024:
        return None
    buffer = ctypes.create_string_buffer(capacity)
    size = ctypes.c_size_t(capacity)
    try:
        libc = ctypes.CDLL(None)
        if libc.sysctl(mib, 3, buffer, ctypes.byref(size), None, 0) or size.value <= 4:
            return None
        argc = ctypes.c_int.from_buffer(buffer).value
        if not 1 <= argc <= 4096:
            return None
        pos = ctypes.sizeof(ctypes.c_int)
        data = memoryview(buffer).cast("B")
        while pos < size.value and data[pos]:
            pos += 1
        while pos < size.value and not data[pos]:
            pos += 1
        args = []
        for _ in range(argc):
            start = pos
            while pos < size.value and data[pos]:
                pos += 1
            if pos >= size.value:
                return None
            args.append(os.fsdecode(bytes(data[start:pos])))
            pos += 1
        return args if os.getppid() == pid else None
    finally:
        ctypes.memset(buffer, 0, capacity)


def _parent_mismatch(rivals, selector):
    """None for the one isolated parent test, else why not. Never names argv contents."""
    if len(rivals) != 1:
        return "competitors " + ",".join(sorted(str(r.get("kind")) for r in rivals)) if rivals else "no parent test bundle"
    parent = rivals[0]
    if parent.get("kind") != "test bundle":
        return f"competitor is a {parent.get('kind')}"
    if parent.get("pid") != os.getppid():
        return "test bundle is not the direct parent"
    argv = _parent_argv()
    if not argv or os.getppid() != parent["pid"]:
        return "parent argv unreadable"
    if len(argv) != 11:
        return f"parent argc {len(argv)}"
    # Match the entire counted vector from release-qualify.sh. Configuration
    # files can append filters, and even an unfamiliar switch may select tests.
    runner = Path(parent.get("comm") or "")
    if not runner.is_absolute() or runner.name != "swiftpm-testing-helper":
        return "parent runner"
    root = Path(__file__).resolve().parents[3] / ".build"
    name = "LogicProMCPPackageTests"
    binary = str((root / "debug" / (name + ".xctest") / "Contents/MacOS" / name).resolve())
    directory = Path(argv[7]).parent.name
    if not re.fullmatch(r"release\.[A-Za-z0-9]{6}", directory):
        return "results directory"
    output = str(root / "live-tests" / directory / "results.xml")
    expected = [
        str(runner), "--test-bundle-path", binary, "--no-parallel", "--filter", selector,
        "--xunit-output", output, binary, "--testing-library", "swift-testing",
    ]
    for index, (seen, want) in enumerate(zip(argv, expected)):
        if seen != want:
            return f"parent argv[{index}] differs"
    return None


def _isolated_parent(rivals, selector):
    return _parent_mismatch(rivals, selector) is None


def _pipeline_ancestor(found):
    """Only an isolated test descended from the live pipeline may borrow its lock."""
    holder = found.get("holder") or {}
    if (found.get("pid_alive") is not True or "pane_pid" in holder
            or not str(holder.get("purpose")).startswith(("release-pipeline native ",
                                                          "release-pipeline qualify-and-tag "))):
        return False
    result = obs.run(["/bin/ps", "-axww", "-o", "pid=,ppid=,comm="], 5)
    if result["returncode"] != 0:
        return False
    parents = {row["pid"]: row["ppid"] for row in parse_process_table(result["stdout"])}
    pid = os.getppid()
    while pid > 1 and pid in parents:
        if pid == found["pid"]:
            return True
        pid = parents.pop(pid)
    return False


def still_exclusive(record, *, parent_test_filter=None):
    """Recheck the original claim and competitor set before continuing live work."""
    taken = record["lock"]
    found = read_lock(taken["path"])
    if not same_lock(taken, found) or (record.get("borrowed") and not _pipeline_ancestor(found)):
        return False
    rivals = competing_now()
    if not rivals["readable"]:
        return False
    if parent_test_filter is None:
        return not rivals["value"]
    return (record.get("parent_test_pid") == os.getppid()
            and _isolated_parent(rivals["value"], parent_test_filter))


@contextlib.contextmanager
def claim(purpose, timeout_s, record, interval_s=5.0, path=None, break_stale=True,
          *, parent_test_filter=None):
    """Hold the live lane for the body of a `with`; release only locally acquired locks.

    `record` is a dict the caller keeps: `lock`, `competing` and `release` are written into it, so
    the evidence has them whether the body finished or raised. The body is entered only when the
    lock was taken AND no competing process was seen; otherwise `record["refused"]` says why and the
    body is not run (the manager yields False). With no `path` and LPM_LIVE_LOCK unusable, it
    refuses the same way, having touched no file.
    """
    borrowed = False
    try:
        if parent_test_filter is not None:
            found = read_lock(path)
            borrowed = _pipeline_ancestor(found)
        if borrowed:
            taken = dict(acquired=True, path=found["path"], holder=found["holder"], identity=found["identity"])
            record["borrowed"] = True
        else:
            taken = wait_and_acquire(purpose, timeout_s, interval_s=interval_s, path=path,
                                     break_stale=break_stale)
    except LockPathUnset as exc:
        record["refused"] = str(exc)
        yield False
        return
    record["lock"] = taken
    try:
        if not taken.get("acquired"):
            record["refused"] = "the live lock was not acquired"
            yield False
            return
        rivals = competing_now()
        record["competing"] = rivals
        if not rivals["readable"]:
            record["refused"] = "the process table could not be read"
            yield False
            return
        if parent_test_filter is not None:
            # A single-test Swift parent can await its own live driver. It
            # cannot authorize any other process, including a second bundle.
            if not _isolated_parent(rivals["value"], parent_test_filter):
                reason = _parent_mismatch(rivals["value"], parent_test_filter) or "parent changed"
                record["refused"] = "missing isolated parent test: " + reason
                yield False
                return
            record["parent_test_pid"] = rivals["value"][0]["pid"]
        if len(rivals["value"]) > int(parent_test_filter is not None):
            record["refused"] = "a LogicProMCP server or test bundle is running"
            yield False
            return
        if borrowed and not same_lock(taken, read_lock(path)):
            record["refused"] = "pipeline lock changed"
            yield False
            return
        # Take this after the census. A server which became active in
        # between holds LOCK_SH, so the check and the run cannot race.
        with contextlib.ExitStack() as stack:
            try:
                stack.enter_context(reserve_logic(pipeline_pid=found["pid"] if borrowed else None))
            except OSError as exc:
                record["refused"] = f"could not reserve Logic: {exc}"
                yield False
                return
            yield True
    finally:
        if borrowed:
            found = read_lock(path)
            record["retained"] = same_lock(taken, found) and _pipeline_ancestor(found)
        elif taken.get("acquired"):
            record["release"] = release(taken)
