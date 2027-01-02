#!/usr/bin/env python3
"""Offline: the live lock, the stale lock, and exclusivity over a fake process table.

The lock path is pointed at a temporary directory through LPM_LIVE_LOCK, never the real one.
Each test names the mutation of exclusive.py it kills.
"""

import fcntl
from unittest import mock
import json
import os
import socket
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(os.path.dirname(HERE)))

from live import exclusive  # noqa: E402


class Lock(unittest.TestCase):

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, "LIVE.lock")
        self.saved = os.environ.get(exclusive.LOCK_ENV)
        os.environ[exclusive.LOCK_ENV] = self.path

    def tearDown(self):
        if self.saved is None:
            os.environ.pop(exclusive.LOCK_ENV, None)
        else:
            os.environ[exclusive.LOCK_ENV] = self.saved
        self.dir.cleanup()

    def test_shell_release_rejects_an_identical_copy(self):
        import subprocess
        script = os.path.join(HERE, "../../../observations/live_lock.py")
        def invoke(*args):
            return subprocess.run([sys.executable, "-B", script, *args], capture_output=True, text=True)
        for replace in (False, True):
            result = invoke("acquire", "test")
            self.assertEqual(result.returncode, 0, result.stderr)
            if replace:
                with open(self.path, "rb") as src, open(self.path + ".new", "wb") as dst:
                    dst.write(src.read())
                os.replace(self.path + ".new", self.path)
            released = invoke("release", result.stdout.strip())
            self.assertEqual(released.returncode, int(replace), released.stderr)
            self.assertEqual(os.path.exists(self.path), replace)

    def test_identical_replacement_or_changed_holder_invalidates_claim(self):
        for replace in (True, False):
            taken = exclusive.acquire("fixture")
            with open(self.path + (".new" if replace else ""), "w") as stream:
                json.dump(taken["holder"] if replace else dict(taken["holder"], purpose="changed"), stream)
            if replace:
                os.replace(self.path + ".new", self.path)
            self.assertFalse(exclusive.still_exclusive({"lock": taken}))
            self.assertFalse(exclusive.release(taken)["released"])
            self.assertTrue(os.path.exists(self.path))
            os.unlink(self.path)

    def test_the_environment_variable_moves_the_lock(self):
        # Kills: lock_path() ignoring LPM_LIVE_LOCK (the tests would then touch the real lane).
        self.assertEqual(exclusive.lock_path(), self.path)

    def test_a_shell_can_hold_the_same_lock_through_a_short_lived_helper(self):
        taken = exclusive.acquire("switch", owner_pid=os.getppid())
        self.assertTrue(taken["acquired"])
        self.assertEqual(exclusive.read_lock()["pid"], os.getppid())
        self.assertFalse(exclusive.acquire("another")["acquired"])
        self.assertTrue(exclusive.release(taken)["released"])

    def test_the_first_taker_wins_and_the_second_is_told_who(self):
        # Kills: O_EXCL dropped from the open flags (a second create would succeed).
        first = exclusive.acquire("first")
        second = exclusive.acquire("second")
        self.assertTrue(first["acquired"])
        self.assertFalse(second["acquired"])
        self.assertEqual(second["found"]["holder"]["purpose"], "first")
        self.assertEqual(second["found"]["pid"], os.getpid())
        self.assertEqual(second["found"]["host"], socket.gethostname())

    def test_a_lock_whose_pid_is_dead_is_stale_and_is_broken(self):
        # Kills: pid_alive answering True for a dead pid, or stale never set.
        with open(self.path, "w") as handle:
            json.dump({"pid": 999999, "host": socket.gethostname(), "purpose": "gone"}, handle)
        found = exclusive.read_lock(alive=lambda pid: False)
        self.assertTrue(found["stale"])
        taken = exclusive.acquire("after", alive=lambda pid: False)
        self.assertTrue(taken["acquired"])
        self.assertEqual(taken["broke_stale"]["was"]["pid"], 999999)
        self.assertTrue(os.path.exists(taken["broke_stale"]["moved_to"]))

    def test_two_recoverers_interleaved_leave_exactly_one_holder(self):
        # Kills: renaming whatever file is at the path after reading it stale (PR #1033 review R3),
        # i.e. the lock not re-read under the recovery flock. The interleaving is the
        # reviewer's: B's whole recovery runs between A's read of the stale lock and A's move. It
        # is injected through `alive`, which A's read calls, so no sleep orders the two.
        dead = 999999
        with open(self.path, "w") as handle:
            json.dump({"pid": dead, "host": socket.gethostname(), "purpose": "gone"}, handle)
        results = {}

        def b_alive(pid):
            return pid != dead

        def a_alive(pid):
            if "b" not in results:
                results["b"] = exclusive.acquire("B", alive=b_alive)
            return pid != dead

        results["a"] = exclusive.acquire("A", alive=a_alive)
        holders = [name for name in ("a", "b") if results[name]["acquired"]]
        self.assertEqual(holders, ["b"])
        with open(self.path) as handle:
            self.assertEqual(json.load(handle)["purpose"], "B")
        self.assertEqual(results["a"]["broke_stale"]["cause"], "the lock changed before recovery")
        self.assertTrue(os.path.exists(exclusive.recover_path(self.path)))

    def test_a_different_stale_lock_found_under_the_flock_is_not_moved(self):
        # Kills: the same-device/inode/bytes comparison dropped from the re-read (moving a stale
        # lock other than the one read). B recovers and takes the lane, then A judges B's pid dead:
        # the file A re-reads is stale, but it is not the file A read, so A leaves it.
        dead = 999999
        with open(self.path, "w") as handle:
            json.dump({"pid": dead, "host": socket.gethostname(), "purpose": "gone"}, handle)
        results = {}

        def a_alive(pid):
            if "b" not in results:
                results["b"] = exclusive.acquire("B", alive=lambda p: p != dead)
            return pid not in (dead, os.getpid())

        results["a"] = exclusive.acquire("A", alive=a_alive)
        self.assertTrue(results["b"]["acquired"])
        self.assertFalse(results["a"]["acquired"])
        self.assertTrue(results["a"]["broke_stale"]["reread"]["stale"])
        self.assertEqual(results["a"]["broke_stale"]["cause"], "the lock changed before recovery")
        with open(self.path) as handle:
            self.assertEqual(json.load(handle)["purpose"], "B")

    def test_the_real_pid_check_sees_a_dead_pid(self):
        # Kills: pid_alive() returning True unconditionally.
        child = os.fork()
        if child == 0:
            os._exit(0)
        os.waitpid(child, 0)
        self.assertIs(exclusive.pid_alive(child), False)
        self.assertIs(exclusive.pid_alive(os.getpid()), True)

    def test_a_live_holder_is_never_broken(self):
        # Kills: breaking any lock that exists.
        exclusive.acquire("holder")
        taken = exclusive.acquire("thief", alive=lambda pid: True)
        self.assertFalse(taken["acquired"])
        self.assertIsNone(taken["broke_stale"])

    def test_a_pidless_lock_cannot_be_proved_stale(self):
        # Kills: an empty lock (live291.sh's `touch`) read as stale.
        open(self.path, "w").close()
        found = exclusive.read_lock(alive=lambda pid: False)
        self.assertFalse(found["stale"])
        self.assertFalse(exclusive.acquire("x", alive=lambda pid: False)["acquired"])

    def test_release_removes_only_its_own_lock(self):
        # Kills: release() unlinking without comparing the token.
        mine = exclusive.acquire("mine")
        os.unlink(self.path)
        theirs = exclusive.acquire("theirs")
        refused = exclusive.release(mine)
        self.assertFalse(refused["released"])
        self.assertTrue(os.path.exists(self.path))
        self.assertTrue(exclusive.release(theirs)["released"])
        self.assertFalse(os.path.exists(self.path))

    def test_waiting_is_bounded_and_says_it_timed_out(self):
        # Kills: wait_and_acquire looping without a deadline or hiding the timeout.
        exclusive.acquire("holder")
        waited = exclusive.wait_and_acquire("waiter", timeout_s=0.3, interval_s=0.1,
                                            alive=lambda pid: True)
        self.assertFalse(waited["acquired"])
        self.assertTrue(waited["timed_out"])
        self.assertGreaterEqual(waited["polls"], 2)

    def test_lock_path_refuses_unset(self):
        # Kills: a default lock path used when LPM_LIVE_LOCK is unset, empty or relative (D7). A
        # default names one scratchpad; a process started with another takes another lock, and
        # exclusivity is lost without a word.
        for value in (None, "", "LIVE.lock"):
            with self.subTest(value=value):
                if value is None:
                    os.environ.pop(exclusive.LOCK_ENV, None)
                else:
                    os.environ[exclusive.LOCK_ENV] = value
                with self.assertRaises(exclusive.LockPathUnset):
                    exclusive.lock_path()
                record = {}
                with exclusive.claim("unset", 0.0, record) as held:
                    self.assertFalse(held)
                self.assertIn(exclusive.LOCK_ENV, record["refused"])
                self.assertNotIn("lock", record)

    def test_a_stale_lock_is_waited_on_when_breaking_is_off(self):
        # Kills: break_stale dropped between claim, wait_and_acquire and acquire (a run told never
        # to break another worker's lock would move a stale one aside and take the lane).
        child = os.fork()
        if child == 0:
            os._exit(0)
        os.waitpid(child, 0)
        body = json.dumps({"pid": child, "host": socket.gethostname(), "purpose": "gone"})
        with open(self.path, "w") as handle:
            handle.write(body)
        self.assertTrue(exclusive.read_lock()["stale"])
        record = {}
        with exclusive.claim("polite", 0.2, record, interval_s=0.1, break_stale=False) as held:
            self.assertFalse(held)
        self.assertFalse(record["lock"]["acquired"])
        self.assertIsNone(record["lock"]["broke_stale"])
        with open(self.path) as handle:
            self.assertEqual(handle.read(), body)
        self.assertEqual(os.listdir(self.dir.name), ["LIVE.lock"])


PS_COMM = """\
    1     0 /sbin/launchd
  501     1 /Applications/Logic Pro.app/Contents/MacOS/Logic Pro
  610   600 /Users/me/.verify-build/bin/LogicProMCP-d7fb006de0ead0e94cf3a6f73eed709a983386dc-0123456789abcdef
  620   600 /usr/bin/python3
  630   600 /Library/Developer/CommandLineTools/usr/bin/xctest
  640   600 /x/.build/debug/LogicProMCPPackageTests.xctest/Contents/MacOS/LogicProMCPPackageTests
  650   600 /x/.build/release/LogicProMCP
"""
PS_ARGS = """\
  620 /usr/bin/python3 live_1020.py --binary /x/.build/release/LogicProMCP
  630 /Library/Developer/CommandLineTools/usr/bin/xctest /x/.build/debug/LogicProMCPPackageTests.xctest
  640 /x/.build/debug/LogicProMCPPackageTests.xctest/Contents/MacOS/LogicProMCPPackageTests
"""


class LogicReservation(unittest.TestCase):
    def test_idle_only_when_open_and_unlocked(self):
        rows = exclusive.parse_process_table(
            "10 1 LogicProMCP\n11 1 LogicProMCP-old\n12 1 LogicProMCP-active\n"
            "13 1 LogicProMCP-own\n14 1 Logic Pro\n15 1 A.xctest/Contents/MacOS/A")
        path = exclusive.logic_path()
        output = (f"p10\0\nf4\0l \0n{path}\0\nf5\0lW\0n/other\0\n"
                  f"p11\0\nf4\0n{path}.old\0\np12\0\nf5\0lR\0n{path}\0\n")
        with mock.patch.object(exclusive.obs, "run", return_value=dict(returncode=0, stdout=output)) as run:
            found = exclusive.competing(rows, (13,))
            self.assertEqual([r["pid"] for r in found], [11, 12, 15])
            self.assertEqual(run.call_args.args[0][-2:], ["-p", "10,11,12"])
            run.return_value = dict(returncode=0, stdout=output + f"p10\0\nf7\0l \0n{path}\0\n")
            self.assertEqual(len(exclusive.competing(rows, (13,))), 4)
            run.return_value = dict(returncode=1, stdout=output)
            self.assertEqual(len(exclusive.competing(rows, (13,))), 4)
            run.return_value = dict(returncode=0, stdout="p10\0\n")
            self.assertEqual(len(exclusive.competing(rows, (13,))), 4)

    def test_claim_closes_the_race_after_the_census(self):
        with tempfile.TemporaryDirectory() as root, mock.patch.object(exclusive, "logic_path", lambda: os.path.join(root, "in-use.lock")), \
                mock.patch.object(exclusive, "competing_now", return_value=dict(readable=True, value=[])):
            path = os.path.join(root, "LIVE.lock")
            with open(exclusive.logic_path(), "a+b") as server:
                fcntl.flock(server, fcntl.LOCK_SH)
                record = {}
                with exclusive.claim("late", 0, record, path=path) as held:
                    self.assertFalse(held)
                self.assertTrue(record["release"]["released"])
                fcntl.flock(server, fcntl.LOCK_UN)
                with exclusive.claim("idle", 0, {}, path=path) as held:
                    self.assertTrue(held)
                    with self.assertRaises(BlockingIOError):
                        fcntl.flock(server, fcntl.LOCK_SH | fcntl.LOCK_NB)
                    with exclusive.reserve_logic(pipeline_pid=os.getpid()):
                        self.assertEqual(server.read(), str(os.getpid()).encode())
                fcntl.flock(server, fcntl.LOCK_SH | fcntl.LOCK_NB)

    def test_reservation_excludes_shared_use_and_keeps_the_inode(self):
        with tempfile.TemporaryDirectory() as root, mock.patch.object(exclusive, "logic_path", lambda: os.path.join(root, "in-use.lock")):
            with open(exclusive.logic_path(), "w+b", buffering=0) as idle:
                with exclusive.reserve_logic():
                    self.assertEqual(idle.read(), str(os.getpid()).encode())
                    with self.assertRaises(BlockingIOError):
                        fcntl.flock(idle, fcntl.LOCK_SH | fcntl.LOCK_NB)
                fcntl.flock(idle, fcntl.LOCK_SH | fcntl.LOCK_NB)
                with self.assertRaises(BlockingIOError), exclusive.reserve_logic():
                    self.fail("reserved while in use")


class Exclusivity(unittest.TestCase):

    def found(self, own=()):
        rows = exclusive.parse_process_table(PS_COMM, PS_ARGS)
        with mock.patch.object(exclusive, "idle_servers", return_value=set()):
            return {r["pid"]: r["kind"] for r in exclusive.competing(rows, own_pids=own)}

    def test_servers_and_test_bundles_are_reported_with_their_pids(self):
        # Kills: the .xctest pattern dropped, or the xctest runner's arguments not consulted.
        self.assertEqual(self.found(), {610: "LogicProMCP server", 630: "test bundle",
                                        640: "test bundle", 650: "LogicProMCP server"})

    def test_a_harness_naming_the_binary_in_its_arguments_is_not_a_server(self):
        # Kills: matching the server pattern against arguments instead of the executable.
        self.assertNotIn(620, self.found())

    def test_logic_itself_is_not_competing(self):
        self.assertNotIn(501, self.found())

    def test_the_run_own_server_is_excluded(self):
        # Kills: own_pids ignored (a run would refuse because of the server it started).
        self.assertNotIn(610, self.found(own=(610,)))


def kinds(*procs):
    """Classify (pid, executable, argv) triples the way the live process table is."""
    comm = "".join(f"{pid} 1 {exe}\n" for pid, exe, _ in procs)
    args = "".join(f"{pid} {argv}\n" for pid, _, argv in procs)
    with mock.patch.object(exclusive, "idle_servers", return_value=set()):
        return {r["pid"]: r["kind"] for r in exclusive.competing(exclusive.parse_process_table(comm, args))}


class BuildIsNotRun(unittest.TestCase):
    """A compile of the test target in another worktree is not a running test bundle (#1816)."""

    TOOLS = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin"
    BUILD = "/w/other/.build/arm64-apple-macosx/debug"

    def test_swift_frontend_compiling_the_test_target_is_allowed(self):
        self.assertEqual(kinds((701, f"{self.TOOLS}/swift-frontend",
                                f"{self.TOOLS}/swift-frontend -frontend -c -module-name LogicProMCPTests "
                                f"-o {self.BUILD}/LogicProMCPPackageTests.build/x.o "
                                f"-emit-module-path {self.BUILD}/Modules/LogicProMCPTests.swiftmodule")), {})

    def test_swift_build_with_tests_is_allowed(self):
        self.assertEqual(kinds((702, f"{self.TOOLS}/swift-build",
                                f"{self.TOOLS}/swift-build --build-tests --product LogicProMCPPackageTests"),
                               (703, "/usr/bin/ld",
                                f"/usr/bin/ld -o {self.BUILD}/LogicProMCPPackageTests.xctest/Contents/MacOS/"
                                f"LogicProMCPPackageTests {self.BUILD}/LogicProMCPPackageTests.build/a.o")), {})

    def test_xctest_running_the_bundle_is_refused(self):
        self.assertEqual(kinds((704, "/Applications/Xcode.app/Contents/Developer/usr/bin/xctest",
                                f"xctest {self.BUILD}/LogicProMCPPackageTests.xctest")), {704: "test bundle"})

    def test_swiftpm_testing_helper_running_the_bundle_is_refused(self):
        bundle = f"{self.BUILD}/LogicProMCPPackageTests.xctest/Contents/MacOS/LogicProMCPPackageTests"
        self.assertEqual(kinds((705, f"{self.TOOLS}/swiftpm-testing-helper",
                                f"{self.TOOLS}/swiftpm-testing-helper --test-bundle-path {bundle} "
                                f"{bundle} --testing-library swift-testing")), {705: "test bundle"})

    def test_an_executable_inside_the_bundle_is_refused(self):
        exe = f"{self.BUILD}/LogicProMCPPackageTests.xctest/Contents/MacOS/LogicProMCPPackageTests"
        self.assertEqual(kinds((706, exe, exe)), {706: "test bundle"})

    def test_a_server_executable_is_refused(self):
        self.assertEqual(kinds((707, "/w/.build/release/LogicProMCP", "/w/.build/release/LogicProMCP")),
                         {707: "LogicProMCP server"})

    def test_the_name_in_an_argument_is_allowed(self):
        self.assertEqual(kinds((708, "/opt/homebrew/bin/rg", "rg LogicProMCP"),
                               (709, "/bin/zsh", "zsh -c swift test --filter LogicProMCPPackageTests")), {})


if __name__ == "__main__":
    unittest.main()
