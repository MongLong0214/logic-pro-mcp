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



class KeyWindow(unittest.TestCase):
    """export-diag2-1749.json: a Main but not Focused project window disables 파일>내보내기; key_window restores it."""

    def fake(self, focused_after_write):
        state = {"Focused": False, "Main": True}
        calls = []
        ui = types.SimpleNamespace(
            v=lambda w, k: state.get(k),
            raise_window=lambda w: calls.append("raise"),
            write=lambda w, k, val: (calls.append("write " + k), state.update({k: focused_after_write} if k == "Focused" else {k: val}), 0)[2],
            app=mock.Mock(),
            ax=types.SimpleNamespace(app=None),
        )
        ui.app.activateWithOptions_.side_effect = lambda o: (calls.append("activate"), state.update(Focused=True))
        return ui, state, calls

    def run_key_window(self, ui):
        with mock.patch.object(logic.time, 'sleep'), mock.patch.object(logic, 'check_lock'), \
                mock.patch.object(logic, 'note'), mock.patch.object(logic, 'wait'):
            logic.UI.key_window(ui, object())

    def test_focused_window_is_left_alone(self):
        ui, state, calls = self.fake(True)
        state["Focused"] = True
        self.run_key_window(ui)
        self.assertEqual(calls, [])

    def test_unfocused_window_is_raised_and_made_key(self):
        ui, state, calls = self.fake(True)
        self.run_key_window(ui)
        self.assertEqual(calls, ["raise", "write Main", "write Focused"])
        self.assertTrue(state["Focused"])

    def test_refused_focus_write_falls_back_to_activation(self):
        ui, state, calls = self.fake(False)
        self.run_key_window(ui)
        self.assertEqual(calls, ["raise", "write Main", "write Focused", "activate", "raise"])
        self.assertTrue(state["Focused"])

    def test_settle_never_sends_escape(self):
        import inspect
        self.assertNotIn('"53"', inspect.getsource(logic.UI.settle))

if __name__ == '__main__':
    unittest.main()
