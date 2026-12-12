"""Synthetic sample generation, mapping and playback without a source recording."""
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
import wave

import numpy as np

from .score_voices.model import FRAMES, LOOP, RATE, InvalidInstrument, parameters, zone
from .score_voices.exs import generate, verify
from .score_voices.preview import play


def two(stereo=False):
    return dict(seed=131, channels=2 if stereo else 1, zones=[
        zone(velocities=(0,95), partials=(1,0,.32), pan=-1 if stereo else 0),
        zone(velocities=(96,127), partials=(1,.7), pan=1 if stereo else 0)])


def measure(data, at, frequency, harmonic):
    sample = data[round(RATE*at):round(RATE*at)+RATE//5]
    energy = np.abs(np.fft.rfft(sample))
    fundamental = int(np.argmax(energy))
    return fundamental*5, energy[frequency*harmonic//5] / energy[frequency//5]


class Voices(unittest.TestCase):
    def setUp(self):
        output = tempfile.TemporaryDirectory()
        self.addCleanup(output.cleanup)
        self.root = Path(output.name)

    def test_collect_multiple_instruments_with_unique_files(self):
        # Logic can collect every instrument into one shared samples directory.
        seen = set()
        for name, model in (("lead", two()), ("pad", two(True))):
            dest = self.root / name
            instrument = generate(model, dest, named=True)
            allowed = verify(dest, model, named=True)
            self.assertEqual(set(allowed), {f.name for f in dest.iterdir()})
            self.assertTrue(seen.isdisjoint(path.casefold() for path in allowed))
            seen.update(path.casefold() for path in allowed)
            self.assertEqual(instrument.suffix, ".exs")
            raw = instrument.read_bytes()
            self.assertEqual(raw[20:84].split(b"\0")[0].decode(), instrument.stem)
            for index in range(2):
                offset = 172 + 2 * 232 + index * 684 + 84 + 336
                sample = raw[offset:offset+256].split(b"\0")[0].decode()
                self.assertIn(sample, allowed)
                self.assertTrue(sample.startswith(instrument.stem))
            again = self.root / (name + "Again")
            generate(model, again, named=True)
            self.assertEqual(verify(again, model, named=True), allowed)
            self.assertTrue(play(dest, model, [(.1,69,90,.3)], 1, named=True).any())
            with self.assertRaises(InvalidInstrument):
                verify(dest, model)

    def test_reflection_impulses_have_geometric_decay(self):
        from .score_voices.generate import _reflections
        from scipy.signal import lfilter
        impulse = np.zeros(5100)
        impulse[0] = 1.
        for side in (0, 1):
            wet = np.zeros_like(impulse)
            for i, n in enumerate((557,811,1117,1543)):
                delay = n + side * (16 + 6*i)
                taps = np.zeros(delay+1)
                taps[0], taps[-1] = 1., -10**(-3*delay / (.68 * RATE))
                wet[delay:] += lfilter([1.], taps, impulse[:-delay])
            expected = impulse + .3 * .25 * lfilter([.4], [1.,-.6], wet)
            np.testing.assert_allclose(_reflections(impulse, (.68,.3), side), expected,
                                       rtol=0., atol=1e-15)

    def test_zones_loop_and_reusable_key_release(self):
        model = two()
        dest = self.root / "first"
        generate(model, dest)
        verify(dest, model)
        raw = (dest / "Voice.exs").read_bytes()
        self.assertEqual(len(raw), 84+88+2*(84+148)+2*(84+600))
        self.assertEqual(struct.unpack_from("<4I", raw), (257,88,0,64))
        self.assertEqual(struct.unpack_from("<4I", raw, 88), (2,0,2,0))
        for i in range(2):
            body = 172+232*i+84
            self.assertEqual(raw[body+1], 69)
            self.assertEqual(tuple(raw[body+9:body+11]), [(0,95),(96,127)][i])
            self.assertEqual(struct.unpack_from("<4I", raw,body+12), (0,88200,4410,83790))
            with wave.open(str(dest / f"Zone{i:03d}.wav"), "rb") as f:
                self.assertEqual(f.getparams()[:4], (1,3,44100,88200))
        events = [(.25,69,88,.5), (1,69,120,.5), (1.75,81,88,2.5)]
        sound = play(dest, model, events, 5)[:,0]
        for at, key, harmonic, weight in [(.39,440,3,.32), (1.1,440,2,.7), (3.8,880,3,.32)]:
            hz, amount = measure(sound, at, key, harmonic)
            self.assertEqual(hz,key)
            self.assertAlmostEqual(amount, weight, delta=.02)
        self.assertLess(np.max(np.abs(sound)),.91)
        self.assertEqual(np.max(np.abs(sound[round(4.32*RATE):])),0)
        self.assertFalse(play(dest, model, [], 3).any())

    def test_stereo_silence_velocity_boundary_and_new_melody(self):
        model = two(True)
        dest = self.root / "panned"
        generate(model, dest)
        events = [(.1,69,95,.25), (.55,69,96,.35), (1.2,81,95,1.5)]
        audio = play(dest, model, events, 3)
        for start, stop, channel in [(.1,.35,0), (.55,.9,1), (1.2,2.7,0)]:
            block = audio[round(start*RATE):round(stop*RATE)]
            self.assertEqual(np.max(np.abs(block[:,1-channel])),0)
            self.assertGreater(np.max(np.abs(block[:,channel])),.1)
        revised = play(dest, model, [(.6,57,96,.45)], 2)
        self.assertFalse(revised[:round(.6*RATE)].any())
        self.assertEqual(measure(revised[:,1], .65, 220, 2)[0],220)
        self.assertFalse(revised[round(1.1*RATE):].any())

    def test_missing_wav_modified_loop_and_forged_media_fail(self):
        model = two()
        dest = self.root / "invalid"
        generate(model,dest)
        path = dest / "Voice.exs"
        original = path.read_bytes()
        for index in [172+84+24, 172+84+92, 636+84, 636+84+336]:
            value = bytearray(original)
            value[index] ^= 1
            path.write_bytes(value)
            with self.assertRaises(InvalidInstrument):
                verify(dest, model)
        path.write_bytes(original)
        sample = dest / "Zone000.wav"
        value = bytearray(sample.read_bytes())
        value[-7] ^= 1
        sample.write_bytes(value)
        with self.assertRaises(InvalidInstrument):
            verify(dest, model)
        sample.unlink()
        with self.assertRaises(InvalidInstrument):
            verify(dest, model)

    def test_reject_samples_time_series_and_invalid_mappings(self):
        for field, value in [("pcm", [0]), ("timestamps", [42]), ("phase", [1]),
                             ("residual", [1]), ("partials", [1]*129),
                             ("velocities", [0,94]), ("velocities", [0,96]),
                             ("envelope", [0,1,1,30]), ("keys", [1,127]),
                             ("level", float("nan")), ("noise", [[1000,100,.2,.01,.1]])]:
            with self.subTest(field=field), self.assertRaises(InvalidInstrument):
                model = two()
                model["zones"][0][field] = value
                parameters(model)

    def test_regenerate_from_parameters_without_a_recording_or_network(self):
        import shutil
        model = two(True)
        model["zones"][1].update(width=.2, pan=.5, room=[.3,.15], noise=[[200,3000,.08,.004,.03]])
        dest = self.root / "original"
        generate(model, dest)
        expected = verify(dest, model)
        fresh = self.root / "isolated"
        package = fresh / "instrument"
        package.mkdir(parents=True)
        for name in ("__init__.py", "model.py", "generate.py", "exs.py"):
            shutil.copyfile(Path(__file__).parent / "score_voices" / name, package / name)
        runner = """
import json, sys
def deny(event, args):
    if event.startswith("socket.") or event in ("subprocess.Popen", "os.system"):
        raise PermissionError()
sys.addaudithook(deny)
sys.path[:0] = [".", *sys.argv[1:]]
from instrument.exs import generate
generate(json.load(sys.stdin), "rebuilt")
"""
        import scipy
        libraries = sorted({str(Path(m.__file__).resolve().parents[1]) for m in (np, scipy)})
        subprocess.run([sys.executable, "-I", "-B", "-c", runner, *libraries],
                       check=True, cwd=fresh, input=parameters(model), timeout=30)
        actual = {p.name: sha256(p.read_bytes()).hexdigest() for p in (fresh/"rebuilt").iterdir()}
        self.assertEqual(actual, expected)
        self.assertEqual(len(expected), 3)
        model["seed"] += 1
        with self.assertRaises(InvalidInstrument):
            verify(dest, model)

    def test_percussion_decay_and_independent_sample_headers(self):
        hit = zone(root=38, articulation="decay", partials=(), envelope=(.001,.02,0,.012),
                   modes=[(145,.9,.063),(392,.24,.025)], noise=[(2000,9000,.06,.001,.04)],
                   sweep=(1.8,.018), width=.6, room=(.25,.08))
        model = dict(seed=19, channels=2, zones=[hit])
        dest = self.root / "hit"
        generate(model, dest)
        exs = (dest/"Voice.exs").read_bytes()
        self.assertEqual(exs[172+84+33], 0)
        self.assertEqual(struct.unpack_from("<4I4s", exs,404), (0x3000101,600,0,0,b"TBOS"))
        ref = exs[488:]
        wav = (dest/"Zone000.wav").read_bytes()
        self.assertEqual(struct.unpack_from("<6I",ref), (wav.index(b"data")+8,88200,44100,24,2,2))
        self.assertEqual(struct.unpack_from("<4sII",ref,28), (b"EVAW", len(wav),0))
        self.assertEqual(ref[336:592].rstrip(b"\0"), b"Zone000.wav")
        sound = play(dest, model, [(.1,38,100,2.3)], 3)
        self.assertGreater(np.max(np.abs(sound[:RATE//2])), .2)
        self.assertLess(np.max(np.abs(sound[RATE:])), .0001)
        self.assertGreater(np.std(sound[:,0] - sound[:,1]), .001)
        (dest/"other.wav").write_bytes(wav)
        with self.assertRaises(InvalidInstrument):
            verify(dest, model)

    def test_sustain_join_preserves_phase_and_refuses_aliased_only_zone(self):
        model = two()
        model["zones"][0].update(stiffness=.0002, sweep=[1.2,.018])
        generate(model,self.root/"loop")
        import soundfile as sf
        data, _ = sf.read(self.root/"loop"/"Zone000.wav")
        lo, hi = LOOP
        np.testing.assert_array_equal(data[hi-1:hi+8], data[lo-1:lo+8])
        bad = dict(seed=0, channels=1, zones=[zone(root=127, partials=[0,1])])
        with self.assertRaises(InvalidInstrument):
            generate(bad, self.root/"bad")
        self.assertFalse((self.root/"bad").exists())

    def test_fit_attributes_shared_chord_bins_and_partitions_dynamics(self):
        from .score_voices.fit import fit
        from .score_voices.model import select
        t = np.arange(RATE) / RATE
        def tone(key, overtones):
            f = 440 * 2**((key - 69)/12)
            return sum(a * np.sin(2*np.pi*f*(i+1)*t) for i,a in enumerate(overtones)) * .18
        quiet, bright = tone(69,[1,0,.32]), tone(69,[1,.7])
        bass = tone(57,[1,.2,.4])
        def row(key, velocity, sound, other=()):
            return dict(key=key, velocity=velocity, articulation="sustain", others=other,
                        samples=np.column_stack((sound,sound)), rate=RATE)
        rows = [row(69,88,quiet), row(69,120,bright), row(57,88,bass)]
        rows += [row(69,88,quiet + 1.3*bass, [(57,88)]) for _ in range(3)]
        observed = fit(rows, seed=123)
        model = observed["sustain"]
        low, high = [model["zones"][select(model,69,v)] for v in (88,120)]
        self.assertEqual(low["root"], 69)
        self.assertEqual(high["root"], 69)
        self.assertAlmostEqual(low["partials"][2]/low["partials"][0], .32, delta=.035)
        self.assertAlmostEqual(high["partials"][1]/high["partials"][0], .7, delta=.035)
        self.assertEqual(model["zones"][select(model,57,88)]["root"], 57)
        self.assertNotIn(b"samples", parameters(model))
        with self.assertRaisesRegex(InvalidInstrument, "unresolved_overlap"):
            fit(rows[3:], seed=123)

    def test_fit_measures_decay_pan_and_pitch_fall(self):
        from .score_voices.fit import fit
        t = np.arange(RATE) / RATE
        x = .28 * np.sin(2*np.pi*220*(t-.055*np.expm1(-t/.055))) * np.exp(-t/.14)
        samples = np.column_stack((x, 0*x))
        row = dict(key=57, velocity=116, rate=RATE, articulation="decay", samples=samples)
        model = fit([row], seed=105)["decay"]
        z = model["zones"][0]
        self.assertAlmostEqual(z["pan"], -1, delta=.03)
        self.assertAlmostEqual(z["envelope"][1], .14, delta=.04)
        self.assertAlmostEqual(z["sweep"][0], 2, delta=.35)
        self.assertAlmostEqual(z["sweep"][1], .055, delta=.03)
        self.assertEqual(z["envelope"][2],0)
        with self.assertRaises(InvalidInstrument):
            fit([dict(row, samples=samples*0)], seed=105)

    def test_fitted_model_plays_an_unseen_key_outside_the_recording(self):
        from .score_voices.fit import fit
        t = np.arange(RATE)/RATE
        signal = .2*(np.cos(2*np.pi*440*t) + .32*np.sin(2*np.pi*1320*t))
        source = np.column_stack([signal,signal])
        model = fit([dict(key=69,velocity=88,samples=source,rate=RATE,articulation="sustain")],
                    seed=83)["sustain"]
        source.fill(0)
        dest = self.root/"fresh"
        generate(model,dest)
        output = play(dest,model,[(1.5,81,88,2)],4)
        self.assertFalse(output[:RATE].any())
        frequency, ratio = measure(output[:,0],3,880,3)
        self.assertEqual(frequency,880)
        self.assertAlmostEqual(ratio,.32,delta=.02)
        self.assertFalse(output[round(3.8*RATE):].any())
