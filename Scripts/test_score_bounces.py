"""Generate a full, two-part comparison matrix without controlling an application."""
from copy import deepcopy
from io import BytesIO
from pathlib import Path
import tempfile
import sys
import unittest
import wave

import mido
import numpy as np

# The song worker uses both directories for its command-line imports.
for folder in (Path(__file__).resolve().parent, Path(__file__).resolve().parent/"song_rebuild"):
    if str(folder) not in sys.path:
        sys.path.append(str(folder))

from .score_bounces.plan import jobs, render, recover, RenderError
from .score_bounces.verify import measure, compare_runs


def score_bytes(empty=False, changed=None):
    midi = mido.MidiFile(type=1, ticks_per_beat=480)
    clock = midi.add_track()
    clock.append(mido.MetaMessage("set_tempo", tempo=500000))
    clock.append(mido.MetaMessage("marker", text="A", time=1 if changed == "marker" else 0))
    clock.append(mido.MetaMessage("end_of_track", time=960 - clock[-1].time))
    for i, name in enumerate(("main", "sub", "melody")):
        lane = midi.add_track(name if changed != "name" or i else "sub")
        lane.append(mido.Message("control_change", channel=i, control=11, value=127))
        tick = 0
        if not empty or (changed == "leftover" and i == 1):
            start, stop = (544, 849) if i == 2 else (48, 432)
            lane.append(mido.Message("note_on", channel=i, note=40 + i, velocity=83, time=start))
            if changed != "release":
                lane.append(mido.Message("note_off", channel=i, note=40 + i, time=stop - start))
                tick = stop
            else:
                tick = start
        at = 899 if changed == "controller_time" else 900
        lane.append(mido.Message("control_change", channel=i, control=11,
                                 value=99 if changed == "controller" else 88, time=at - tick))
        lane.append(mido.MetaMessage("end_of_track", time=960 - at))
    data = BytesIO()
    midi.save(file=data)
    return data.getvalue()


def material():
    return dict(project=b"project data", source=b"untouched project", inputs=b"manifest",
                voices=b"bank definition", revision=b"revision manifest",
                **{"midi/part": score_bytes(), "midi/other": score_bytes(True)})


def revision():
    parts = {"bass": dict(tracks=["main", "sub"], spans=[[2205, 19845]]),
             "lead": dict(tracks=["melody"], spans=[[25000, 39000]])}
    from .score_bounces.revision import file_digests, score_pair
    info = score_pair(score_bytes(), score_bytes(True), parts)
    return dict(files=file_digests(material()), source="source", project="copy", revision="frozen", inputs="audio",
                voices="samples", score=info["score"], empty_score=info["empty_score"],
                controls=info["controls"], bars=[0, 22050, 44100], padding=4410,
                stage="final", gain_db=0, parts=parts)


def wav(path, data, rate=44100):
    with wave.open(str(path),"wb") as out:
        out.setparams((2,3,rate,len(data),"NONE","not compressed"))
        pcm = np.rint(data * 8388608).astype("<i4")
        out.writeframes(pcm.view(np.uint8).reshape(-1,4)[:,:3].tobytes())


class Host:
    def __init__(self, fault=""):
        self.state = {"project":"copy","revision":"frozen","mutes":[False,False,True],"cycle":True}
        self.original = deepcopy(self.state)
        self.fault = fault
        self.empty = revision()["empty_score"]
        self.count = 0

    def read_inputs(self):
        return dict(files=material(), source="source", inputs="audio", voices="samples",
                    primary=score_bytes(), empty=score_bytes(True))

    def snapshot(self):
        return deepcopy(self.state)

    def restore(self, state):
        self.state = deepcopy(state)

    def set_target(self, spec):
        self.state = deepcopy(spec)
        self.count += 1

    def observe(self):
        row = self.snapshot()
        for item in row["tracks"]:
            item["inspector"] = item["region"] = item["mute"]
        if self.fault == "focus":
            row["project"] = "other"
        if self.fault == "range":
            row["range"][0] += 1
        if self.fault == "mute":
            row["tracks"][0]["region"] = not row["tracks"][0]["mute"]
        if self.fault == "bypass":
            row["controls"] = "different"
        if self.fault == "track":
            row["tracks"].append(row["tracks"][0])
        return row

    def bounce(self,path):
        if self.fault == "interrupt":
            raise KeyboardInterrupt()
        data = np.zeros((44100,2))
        for track in self.state["tracks"]:
            if self.state["score"] == self.empty or track["mute"]:
                continue
            if track["part"] == "bass":
                data[2205:19845] += [.05,-.08]
            elif self.fault != "missing":
                data[25000:39000] += [.17,-.14]
        if self.fault == "hidden":
            data[14000] += .001
        if self.fault == "tail":
            data[-1] = .2
        if self.fault == "clip":
            data[5000] = -1.
        if self.fault == "truncated":
            data = data[:-1]
        if self.fault == "filename":
            path = path.with_name("other.wav")
        wav(path,data)
        return path


class Bounces(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.plan = revision()

    def test_logic_files_reject_float_and_even_one_missing_frame(self):
        import soundfile as sf
        from .song_rebuild import renders
        live = renders.bounced(dict(bars=[0, 10], names=dict(mix="Mix", silence="Silence",
                                empty="No Notes", parts={}, without={})))
        for frames, subtype, error in [(10, "FLOAT", "format"), (9, "PCM_24", "truncated")]:
            sf.write(self.root/"Mix.wav", np.zeros((frames, 2)), 44100, subtype=subtype)
            self.assertIn(error + ":Mix", renders.judge(self.root, live, slack=7))

    def test_two_reopens_include_controller_only_score_and_restore_on_failure(self):
        from contextlib import contextmanager
        from .song_rebuild.renders import capture_pair
        opened = []

        @contextmanager
        def reopen():
            host = Host("bypass" if len(opened) == 3 else "")
            opened.append(host)
            try:
                yield host
            finally:
                self.assertEqual(host.state, host.original)

        result = capture_pair(reopen, self.plan, self.root, deterministic=True)
        self.assertTrue(result["repeat"]["identical"])
        self.assertEqual([h.count for h in opened], [7, 7])
        for take in result["runs"]:
            self.assertEqual(take["files"]["no_notes"]["score"], self.plan["empty_score"])
        other = self.root / "bad"
        other.mkdir()
        with self.assertRaisesRegex(RenderError, "target_changed"):
            capture_pair(reopen, self.plan, other, deterministic=True)

    def test_deterministic_mix_isolates_removals_and_both_silence_cases(self):
        host = Host()
        first = render(host,self.plan,self.root/"one")
        second = render(host,self.plan,self.root/"two")
        self.assertEqual(host.state,host.original)
        self.assertEqual(len(first["files"]),7)
        self.assertEqual(first["files"]["muted"]["peak"],0)
        self.assertEqual(first["files"]["no_notes"]["peak"],0)
        self.assertEqual(first["files"]["mix"]["frames"],44100)
        self.assertEqual(first["files"]["mix"]["encoding"],"PCM24")
        self.assertEqual(first["files"]["bass"]["pcm"],first["files"]["remove-lead"]["pcm"])
        self.assertEqual(first["files"]["lead"]["pcm"],first["files"]["remove-bass"]["pcm"])
        self.assertTrue(compare_runs(first,second,deterministic=True)["identical"])
        self.assertEqual(host.count,14)

    def test_every_failure_restores_settings_and_mutes(self):
        for fault in ("hidden","tail","clip","missing","focus","range","bypass","mute","track","filename","truncated"):
            host = Host(fault)
            with self.subTest(fault=fault):
                with self.assertRaises(RenderError):
                    render(host,self.plan,self.root/fault)
                self.assertEqual(host.original,host.state)

    def test_interruption_and_restart_restore_only_the_bound_copy(self):
        host = Host("interrupt")
        with self.assertRaises(KeyboardInterrupt):
            render(host,self.plan,self.root/"stop")
        self.assertEqual(host.original,host.state)
        class Crashed(Host):
            def restore(self, state):
                raise RuntimeError("connection gone")
        lost = Crashed()
        with self.assertRaises(RuntimeError):
            render(lost,self.plan,self.root/"lost")
        host = Host()
        host.state["project"]="other"
        with self.assertRaises(RenderError):
            recover(host,self.plan,self.root/"lost")
        host.state = lost.state
        recover(host,self.plan,self.root/"lost")
        self.assertEqual(host.state,host.original)

    def test_changed_pcm_in_a_completed_render_is_detected(self):
        directory = self.root/"check"
        report = render(Host(),self.plan,directory)
        path = directory/"mix.wav"
        file = bytearray(path.read_bytes())
        file[444] ^= 1
        path.write_bytes(file)
        with self.assertRaises(RenderError):
            measure(directory,self.plan,expected=report["digest"])

    def test_reject_foreign_project_changed_score_and_ambiguous_ranges(self):
        for change in (dict(source="copy"), dict(empty_score=self.plan["score"]), dict(bars=[1,99]),
                       dict(bars=[0,1,1]), dict(padding=0), dict(stage="unobserved")):
            with self.subTest(change=change), self.assertRaises(RenderError):
                jobs(dict(self.plan,**change))
        self.plan["parts"]["lead"]["tracks"].append("main")
        with self.assertRaises(RenderError):
            jobs(self.plan)
