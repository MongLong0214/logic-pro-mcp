"""Offline ctypes smoke for the live AX/CF bindings (cfbridge.py, score_rebuild/logic.py), macOS only. Every bound
read is called with the kind of value the live code passes, against this test's own pid; the two AX writes
(set-value, perform-action) are swapped for recorders behind the real declared prototype, so ctypes converts their
arguments exactly as it would live and nothing reaches AX. No event is posted. AX statuses such as -25208/-25211 are
fine here: the failure this catches is a ctypes.ArgumentError or a crash (live 20:36: a value()-converted element
passed back to AXUIElementCopyAttributeValue)."""
import ctypes, os, types, unittest
from unittest import mock

from Scripts.score_rebuild import logic
from Scripts.verify.live import cfbridge as axb


class Lib:
    """`real` with some functions replaced by Python ones under the real restype/argtypes."""

    def __init__(self, real, **impl):
        self.real = real
        for name, fn in impl.items():
            f = getattr(real, name)
            setattr(self, name, ctypes.CFUNCTYPE(f.restype, *f.argtypes)(fn))

    def __getattr__(self, name):
        return getattr(self.real, name)


class Bindings(unittest.TestCase):
    def setUp(self):
        self.cf, self.cg, self.lib = axb.libs()
        self.s = axb.AX(os.getpid(), messaging_timeout_s=0.5)
        self.addCleanup(self.s.close)
        with mock.patch.object(logic.UI, 'windows', return_value=[]), mock.patch.object(logic, 'idle', return_value=999), \
                mock.patch.object(logic, 'clear_host'), mock.patch.object(logic.UI, 'activate'):
            self.ui = logic.UI(types.SimpleNamespace(processIdentifier=os.getpid), self.s)  # runs UI's own declarations
        self.sets = []

        def record(e, key, value):  # AXUIElementSetAttributeValue never reaches AX
            self.sets.append((e, axb.to_python(key), axb.to_python(value)))
            return 0
        self.s.ax = Lib(self.lib, AXUIElementSetAttributeValue=record, AXUIElementPerformAction=lambda e, a: 0)

    def test_cf_and_cg_reads_accept_live_values(self):
        cf, cg = self.cf, self.cg
        key = axb.cfstring('AXRole')
        try:
            self.assertEqual(axb.to_python(key), 'AXRole')
            self.assertEqual(cf.CFRetain(key), key); cf.CFRelease(key)
            self.assertTrue(cf.CFEqual(key, key)); self.assertFalse(cf.CFEqual(key, self.s.app))
            desc = cf.CFCopyDescription(key)
            self.assertIn('AXRole', axb.to_python(desc)); cf.CFRelease(desc)
        finally:
            cf.CFRelease(key)
        for name, want in (('kCFBooleanTrue', True), ('kCFBooleanFalse', False), ('kCFNull', None)):
            self.assertIs(axb.to_python(ctypes.c_void_p.in_dll(cf, name).value), want)
        self.assertIsInstance(axb.copy_owned(cg.CGWindowListCopyWindowInfo, 1 | 16, 0), list)  # CFArray of CFDictionary
        self.assertIsInstance(axb.copy_owned(cg.CGSessionCopyCurrentDictionary), dict)
        self.assertEqual(cg.CGWindowLevelForKey(4), 0)  # kCGNormalWindowLevelKey
        self.assertIsInstance(logic.keyboard_id(), str)  # Carbon TIS + its own CF declarations

    def test_ax_reads_accept_raw_refs(self):
        s, ax = self.s, self.lib
        self.assertEqual(s.timeout_status, 0)
        self.assertEqual(self.cf.CFGetTypeID(s.app), ax.AXUIElementGetTypeID())
        self.assertEqual(axb.to_python(s.app), {'ax_element': True})
        self.assertIsInstance(ax.AXIsProcessTrusted(), bool)
        self.assertIsInstance(s.copy(s.app, 'AXFocusedUIElement')[0], int)
        self.assertIsInstance(s.value(s.app, 'AXRole')['status'], int)
        self.assertIsInstance(s.elements(s.app, 'AXWindows')['status'], int)
        self.assertTrue(s.same(s.app, s.app))
        desktop = ax.AXUIElementCreateSystemWide()
        self.assertTrue(desktop)
        try:
            for root in (s.app, desktop):  # tap()'s hit test, with point()'s int coordinates
                hit = ctypes.c_void_p()
                self.assertIsInstance(ax.AXUIElementCopyElementAtPosition(root, 1, 1, ctypes.byref(hit)), int)
                if hit.value:
                    self.cf.CFRelease(hit.value)
        finally:
            self.cf.CFRelease(desktop)

    def test_a_converted_value_is_refused_where_an_element_is_expected(self):
        converted, key = axb.to_python(self.s.app), axb.cfstring('AXRole')
        try:
            with self.assertRaisesRegex(ctypes.ArgumentError, 'argument 1: TypeError: wrong type'):
                self.lib.AXUIElementCopyAttributeValue(converted, key, ctypes.byref(ctypes.c_void_p()))
            with self.assertRaises(ctypes.ArgumentError):
                self.s.same(converted, self.s.app)
        finally:
            self.cf.CFRelease(key)

    def test_editing_reads_focus_on_own_pid(self):
        self.assertIs(self.ui.editing(), True)  # own pid has no focused element: unreadable reads as editing
        asked, real = [], self.lib.AXUIElementCopyAttributeValue

        def answer(e, key, out):  # Answer the focus read with a real AXUIElementRef so it goes back into AX.
            name = axb.to_python(key); asked.append((name, e))
            if name == 'AXFocusedUIElement':
                out[0] = self.cf.CFRetain(e)
                return 0
            return real(e, key, out)
        self.s.ax = Lib(self.lib, AXUIElementCopyAttributeValue=answer)
        self.assertIs(self.ui.editing(), True)
        self.assertEqual(asked, [('AXFocusedUIElement', self.s.app), ('AXRole', self.s.app)])

    def test_writes_build_real_cf_values(self):
        for val in (True, False, 2.5, 7, 'x'):
            self.assertEqual(self.ui.write(self.s.app, 'Value', val), 0)
        self.assertEqual([(type(v), v) for _, _, v in self.sets],
                         [(bool, True), (bool, False), (float, 2.5), (float, 7.0), (str, 'x')])
        self.sets.clear()
        logged = []
        self.ui.log = lambda event, payload: logged.append(event)
        self.ui.v = lambda e, k: {'w': 0.0, 'h': 0.0}
        with mock.patch.object(logic.time, 'sleep'):
            self.ui.fit_window(self.s.app)  # AXUIElementIsAttributeSettable and AXValueCreate as declared there
        self.assertEqual([(k, sorted(v)) for _, k, v in self.sets], [('AXPosition', ['x', 'y']), ('AXSize', ['h', 'w'])])
        self.assertIn('window size settable', logged)




class Settle(unittest.TestCase):
    def test_settle_never_sends_escape(self):
        import inspect
        self.assertNotIn('"53"', inspect.getsource(logic.UI.settle))


class Popup(unittest.TestCase):
    """22:23 bounce failure: a popup's AXMenu appeared late. popup() writes a settable value, else waits for the menu."""

    def fake(self, settable, menu_after_presses, write_works=False):
        state = dict(value="24비트", presses=0, finds=0)
        calls = []
        def press(e, w):
            calls.append("press " + e)
            if e == "popup":
                state["presses"] += 1
            else:
                state["value"] = e
        def find(e, role, depth=10):
            state["finds"] += 1
            return ["menu"] if state["presses"] >= menu_after_presses and state["finds"] > 3 else []
        def write(e, k, val):
            calls.append("write")
            if write_works:
                state["value"] = val
            return 0
        ui = types.SimpleNamespace(
            v=lambda e, k: state["value"], settable=lambda e, k: settable, write=write, press=press, find=find,
            get=lambda e, role, name, depth=1: name)
        return ui, state, calls

    def run_popup(self, ui):
        with mock.patch.object(logic.time, 'sleep'):
            logic.UI.popup(ui, "w", "popup", "32비트 부동소수")

    def test_settable_value_needs_no_menu(self):
        ui, state, calls = self.fake(settable=True, menu_after_presses=99, write_works=True)
        self.run_popup(ui)
        self.assertEqual(calls, ["write"])

    def test_late_menu_is_waited_for(self):
        ui, state, calls = self.fake(settable=False, menu_after_presses=1)
        self.run_popup(ui)
        self.assertEqual(calls, ["press popup", "press 32비트 부동소수"])
        self.assertEqual(state["value"], "32비트 부동소수")

    def test_absent_menu_after_two_presses_fails(self):
        ui, state, calls = self.fake(settable=False, menu_after_presses=99)
        with mock.patch.object(logic, 'wait', side_effect=TimeoutError), self.assertRaisesRegex(RuntimeError, 'popup_menu_absent'):
            logic.UI.popup(ui, "w", "popup", "32비트 부동소수")
        self.assertEqual(calls, ["press popup", "press popup"])



class OutputJournal(unittest.TestCase):
    """22:29: a float-depth op's journal refused the next 24-bit op (settings_version_changed); depth is a set now."""

    def test_either_depth_reuses_the_journal(self):
        import tempfile
        from pathlib import Path
        from Scripts.score_rebuild import storage
        with tempfile.TemporaryDirectory() as d:
            prefs = storage.Preferences(Path(d).resolve())
            before = {"812": "24비트", "295": "자동"}
            want = {"812": sorted(logic.DEPTHS), "295": "오프라인"}
            self.assertEqual(prefs.remember("output", before, want), before)
            left = {"812": "32비트 부동소수", "295": "오프라인"}  # an aborted float op left its settings behind
            self.assertEqual(prefs.remember("output", left, want), before)
            with self.assertRaises(storage.Refuse):
                prefs.remember("output", {"812": "16비트", "295": "자동"}, want)



class RestoreDepth(unittest.TestCase):
    """22:51: a baseline op forced float depth on every bounce; the restore bounce wrote 24-bit and the float-size wait
    timed out twice. read_render must get the depth Logic wrote."""

    def test_restore_bounce_reads_the_output_depth(self):
        seen = {}
        ui = types.SimpleNamespace(
            mute_state=lambda: {}, render_dialog=lambda: "w", configure=lambda w, mode, depth: None,
            press=lambda e, w, closes=False: None, get=lambda w, role, name: name, log=lambda *a: None, panel=lambda p, c: None,
            output={"812": "24비트"}, root=__import__("pathlib").Path(__import__("tempfile").mkdtemp()).resolve(),
            read_render=lambda name, before, start, mode, depth: seen.update(depth=depth))
        with mock.patch.object(logic, 'check_lock'), mock.patch.object(logic, 'note'), \
                mock.patch.object(logic, 'private', side_effect=lambda p: p):
            logic.Session.bounce(ui, "reset-1", "restore", "32비트 부동소수")
        self.assertEqual(seen["depth"], "24비트")

if __name__ == '__main__':
    unittest.main()
