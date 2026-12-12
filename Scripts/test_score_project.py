"""Synthetic, private packages and independent binding observations."""
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import numpy as np

from .score_project.package import revision, fingerprint, check_samples, Incomplete
from .score_project.binding import bind, verify_reopen
from .score_project.diagnostic import check_zones


class Project(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.source = self.root/"Original.logicx"
        self.project = Path("Alternatives/000/ProjectData")
        (self.source/self.project).parent.mkdir(parents=True)
        (self.source/self.project).write_bytes(b"original")
        self.target = self.root/"versions"
        self.original = fingerprint(self.source)

    def test_edit_only_an_independent_copy(self):
        with revision(self.source,self.target,self.original) as owned:
            self.assertEqual(fingerprint(owned),self.original)
            (owned/self.project).write_bytes(b"new version")
        with revision(self.source,self.target,self.original) as other:
            self.assertNotEqual(owned,other)
            self.assertEqual(fingerprint(other),self.original)
        self.assertNotEqual(fingerprint(owned),self.original)
        self.assertEqual(fingerprint(self.source),self.original)

    def test_no_nested_destination_alias_or_changed_original(self):
        for target in (self.source, self.source/"inside"):
            with self.assertRaises(Incomplete), revision(self.source,target,self.original):
                self.fail("nested write")
        alias = self.source/"alias"
        alias.symlink_to(self.source/self.project)
        with self.assertRaises(Incomplete):
            fingerprint(self.source)
        alias.unlink()
        with self.assertRaisesRegex(Incomplete, "source_changed"):
            with revision(self.source,self.target,fingerprint(self.source)):
                (self.source/self.project).write_bytes(b"concurrent")

    def test_packaged_samples_are_an_exact_allowlist(self):
        with revision(self.source,self.target,self.original) as owned:
            sub = owned/"Media"/"Samples"/"Voice"
            sub.mkdir(parents=True)
            sample = sub/"Zone.wav"
            sample.write_bytes(b"generated")
            expected = {"Voice/Zone.wav":sha256(b"generated").hexdigest()}
            check_samples(owned,expected)
            for name in ("unknown.wav","hidden.bin","track.aif"):
                extra = sub/name
                extra.write_bytes(b"RIFF"+bytes(4)+b"WAVE")
                with self.assertRaises(Incomplete):
                    check_samples(owned,expected)
                extra.unlink()
            sample.write_bytes(b"other")
            with self.assertRaises(Incomplete):
                check_samples(owned,expected)
            sample.unlink()
            with self.assertRaises(Incomplete):
                check_samples(owned,expected)

    @staticmethod
    def signal(stereo=True):
        samples = np.zeros((6*44100,2))
        for start,end,hz,k,r,channel in [(.25,.75,440,3,.32,0),(1,1.5,440,2,.7,1),(1.75,4.25,880,3,.32,0)]:
            a,b = round(start*44100),round(end*44100)
            phase = np.arange(b-a) * 2*np.pi * hz / 44100
            samples[a:b,channel] = .36*(np.sin(phase)+r*np.sin(k*phase))
        if not stereo:
            samples[:] = samples.sum(axis=1)[:,None]
        return samples

    def test_changed_label_never_qualifies_the_wrong_sound(self):
        for stereo in (False,True):
            verified = check_zones(self.signal(stereo),44100,stereo=stereo)
            self.assertEqual([row["hz"] for row in verified], [440,440,880])
        for fault in ("leak","missing sustain","shift","harmonic"):
            audio = self.signal()
            if fault == "leak":
                audio[:,1] += .1*audio[:,0]
            elif fault == "missing sustain":
                audio[3*44100:] = 0
            elif fault == "shift":
                audio = np.roll(audio,44100,axis=0)
            else:
                audio[:44100,0] += .08*np.sin(2*np.pi*1320*np.arange(44100)/44100)
            with self.subTest(fault=fault),self.assertRaises(Incomplete):
                check_zones(audio,44100,stereo=True)

    def test_duplicate_names_cannot_mask_a_failed_focus_or_changed_panel(self):
        wanted = dict(project="copy",epoch=2,header="right",region="phrase",strip="second")
        target = self.root/"Voice.exs"
        target.write_bytes(b"generated")
        class Adapter:
            def __init__(host):
                host.focus = dict(wanted)
                host.events = []
                host.panel = target
            def select(host, header):
                host.events.append("select")
                return True
            def read_focus(host):
                return dict(host.focus, inspector=host.focus["strip"], name="Keys")
            def load_sampler(host):
                host.events.append("sampler")
            def read_inserts(host):
                return dict(instrument="Sampler", active_effects=[])
            def choose_instrument(host,path):
                host.events.append("panel")
                return host.panel
            def accept(host):
                host.events.append("accept")
            def loaded(host):
                return dict(instrument="Sampler", name="Voice", file=target)
            def diagnostic(host):
                return self.signal(),44100
        host = Adapter()
        host.focus.update(header="left",strip="first")
        with self.assertRaises(Incomplete):
            bind(host,wanted,target,sha256(b"generated").hexdigest(),stereo=True)
        self.assertEqual(host.events,["select"])
        host = Adapter()
        host.panel = self.root/"Wrong.exs"
        with self.assertRaises(Incomplete):
            bind(host,wanted,target,sha256(b"generated").hexdigest(),stereo=True)
        self.assertNotIn("accept",host.events)
        self.assertEqual(len(bind(Adapter(),wanted,target,sha256(b"generated").hexdigest(),stereo=True)),3)

    def test_reopen_needs_both_native_and_exported_marker_evidence(self):
        expected = dict(project="owned", score="midi", instruments="voices", markers=[("A",0),("A",3840)],
                        controls="cc", clock="tempo", tracks=["one","two"])
        proof = dict(expected,complete=True, audio_regions=[], external_midi=[], frozen=[], hidden=[],
                     missing_media=[], staging_available=False, exported_markers=expected["markers"])
        verify_reopen(expected,proof)
        for name,value in [("markers",[]),("exported_markers",[]),("audio_regions",["clip"]),
                           ("staging_available",True),("missing_media",["zone"]),("controls","changed"),
                           ("project","other"),("hidden",["unseen"]),("tracks",["one"])]:
            with self.subTest(field=name),self.assertRaises(Incomplete):
                verify_reopen(expected,dict(proof,**{name:value}))
