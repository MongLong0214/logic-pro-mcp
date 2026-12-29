import unittest
from types import SimpleNamespace

import probe_306 as probe

IMAGE = probe.BUNDLE / "Contents/MacOS/Raum"
STAT = SimpleNamespace(st_ino=4242, st_dev=0x1000012)
LSOF = f"p77\nf5\nn{IMAGE}\nD0x1000012\ni4242\nf6\nn/usr/lib/libc.dylib\nD0x1000012\ni9\n"


class ProofTests(unittest.TestCase):
    def mapped(self, text=LSOF):
        return probe.mapped_in_bundle([77, 78], run=lambda *a, **k: SimpleNamespace(stdout=text))

    def test_only_apples_unit_hosts_count(self):
        rows = "  5 /System/Library/Frameworks/X/AUHostingServiceXPC_arrow\n  6 /tmp/AUHostingServiceXPC_arrow\n 7 /sbin/launchd\n"
        self.assertEqual(probe.unit_hosts(run=lambda *a, **k: SimpleNamespace(stdout=rows)), [5])

    def test_lsof_is_filtered_to_the_bundle(self):
        self.assertEqual(self.mapped(), [(str(IMAGE), 0x1000012, 4242)])

    def test_mapped_claim_needs_the_same_file_and_inode(self):
        ok = self.mapped()
        self.assertTrue(probe.proof_agrees(probe.MAPPED_PROOF, None, ok, IMAGE, STAT))
        self.assertFalse(probe.proof_agrees(probe.MAPPED_PROOF, None, self.mapped(LSOF.replace("i4242", "i1")), IMAGE, STAT))
        self.assertFalse(probe.proof_agrees(probe.MAPPED_PROOF, None, [], IMAGE, STAT))
        self.assertFalse(probe.proof_agrees(probe.MAPPED_PROOF, None, ok + [("x/y", 1, 2)], IMAGE, STAT))
        self.assertFalse(probe.proof_agrees(probe.MAPPED_PROOF, 66311, ok, IMAGE, STAT))

    def test_registry_claim_needs_the_registry_and_unknown_claims_fail(self):
        self.assertTrue(probe.proof_agrees(probe.REGISTRY_PROOF, 66311, [], IMAGE, STAT))
        self.assertFalse(probe.proof_agrees(probe.REGISTRY_PROOF, None, self.mapped(), IMAGE, STAT))
        self.assertFalse(probe.proof_agrees(None, 66311, self.mapped(), IMAGE, STAT))


class CandidateTests(unittest.TestCase):
    def test_missing_page_needs_a_controls_refusal_before_writing(self):
        reply = dict(state="C", write_attempted=False, error="plugin_view_not_confirmed")
        self.assertTrue(probe.missing_page_refused(reply))
        reply.update(error="window_identity_unresolved")
        self.assertFalse(probe.missing_page_refused(reply))
        reply.update(plugin_window_read_failure="-25204", what_was_observed="the table census was unreadable",
                     opener_action_attempted=False)
        self.assertTrue(probe.missing_page_refused(reply))
        for change in (dict(write_attempted=True), dict(state="B"), dict(opener_action_attempted=True),
                       dict(what_was_observed="the editor census was unreadable")):
            self.assertFalse(probe.missing_page_refused(dict(reply, **change)))

    def test_remove_uses_physical_slot_and_requires_one_match(self):
        from measure_306_candidates import remove_candidate
        calls = []
        rows = [dict(name="Vinyl", occupied=True, read_status="ok", insert=3)]

        def call(op, params):
            calls.append((op, params))
            return {"plugins": rows}, False

        it = SimpleNamespace(call=call)
        remove_candidate(it, "Vinyl")
        self.assertEqual(calls[-1], ("mixer.remove_plugin", dict(track=0, slot=3, plugin_name="Vinyl", confirmed=True)))
        rows.append(dict(rows[0], insert=0))
        with self.assertRaises(ValueError):
            remove_candidate(it, "Vinyl")
        self.assertEqual(calls[-1][0], "plugins.get_inventory")

    def test_measured_displays_and_registration(self):
        vinyl, trash = probe.UNITS["Vinyl"], probe.UNITS["Trash"]
        self.assertEqual([vinyl.display(n) for n in [300, 299, 125, 375]], ["+0.00", "-0.10", "-17.5", "+7.50"])
        self.assertEqual([trash.display(n) for n in [100, 99, 25, 75]], ["100.0", "99.0", "25.0", "75.0"])
        for spec in (vinyl, trash):
            self.assertTrue(probe.proof_agrees(probe.REGISTRY_PROOF, spec.component, [], IMAGE, STAT, spec.component))
            self.assertFalse(probe.proof_agrees(probe.REGISTRY_PROOF, 66311, [], IMAGE, STAT, spec.component))

    def test_step_and_two_distinct_values_restore_at_both_limits(self):
        from measure_306_candidates import targets
        for start in (0, 1, 50, 100):
            step, back, first, second, restored = targets(0, 100, start)
            self.assertEqual(abs(step-start), 1)
            self.assertEqual((back, restored), (start, start))
            self.assertEqual(len({start, step, first, second}), 4)
        self.assertEqual(targets(None, 100, 0), [])


if __name__ == "__main__":
    unittest.main()
